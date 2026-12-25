import Foundation
import Observation

enum MicError: Error {
    case denied, unavailable, interrupted, routeChanged
}

@MainActor
protocol Microphone: AnyObject {
    func authorize() async throws
    func start(onFailure: @escaping @MainActor @Sendable (Error) -> Void) throws -> AsyncStream<Data>
    func stop()
}

struct AudioWindow {
    struct Frame {
        let start: Int
        let pcm: Data
        var end: Int { start + pcm.count / 2 }
    }

    static let samplesPerMs = 24
    static let capacity = 30_000 * samplesPerMs
    static func level(_ pcm: Data) -> Int {
        let peak = pcm.withUnsafeBytes { bytes in
            var peak = 0
            for offset in stride(from: 0, to: bytes.count - 1, by: 16) {
                peak = max(peak, abs(Int(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))))
            }
            return peak
        }
        guard peak > 32 else { return 0 }
        return min(10, Int(log2(Double(peak))) - 4)
    }
    private var frames = [Frame]()
    private(set) var captured = 0
    private(set) var sent = 0
    var oldest: Int { frames.first?.start ?? captured }
    var next: Frame? { frames.first { $0.start >= sent } }
    var pendingMs: Int { (captured - sent) / Self.samplesPerMs }

    mutating func append(_ pcm: Data) -> Bool {
        let frame = Frame(start: captured, pcm: pcm)
        captured = frame.end
        frames.append(frame)
        discard(through: captured - Self.capacity)
        let overflow = oldest > sent
        sent = max(sent, oldest)
        return overflow
    }

    mutating func discard(through sample: Int) {
        while let first = frames.first, first.end <= sample { frames.removeFirst() }
        if let first = frames.first, first.start < sample {
            frames[0] = Frame(start: sample, pcm: Data(first.pcm.dropFirst((sample - first.start) * 2)))
        }
    }

    mutating func advance(past frame: Frame) { sent = max(sent, frame.end) }
    mutating func rewind() { sent = oldest }
}

@Observable @MainActor
final class Recorder {
    enum Phase { case idle, connecting, live, finishing }
    enum Link { case streaming, buffering, rotating, reconnecting, catchingUp }
    enum Alert { case stopped, audioLost }
    private(set) var phase = Phase.idle
    private(set) var link = Link.streaming
    var meeting: Meeting
    private(set) var notice: String?
    private(set) var microphoneDenied = false
    private(set) var storageError = false
    private(set) var elapsed: Int
    private(set) var elapsedSeconds: Int
    private(set) var inputLevel = 0
    private(set) var bufferedSeconds = 0
    private(set) var droppedAudio = false

    private let store: DraftStore
    private let mic: Microphone
    private let rotateAfterMs: Int
    private let retryDelay: Duration
    private var connect: (@MainActor () async throws -> RealtimeStream)?
    private var socket: RealtimeStream?
    private var opener: Task<Void, Never>?
    private var capture: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var transcript = Transcript(offset: 0)
    private var prefix = ""
    private var replay: (start: Int, end: Int, confirmed: String)?
    private var audio = AudioWindow()
    private var lastAudio = ContinuousClock.now
    private var lastCheckpoint = ContinuousClock.now
    private var deadline: ContinuousClock.Instant?
    private var pingDeadline: ContinuousClock.Instant?
    private var stopDeadline: ContinuousClock.Instant?
    private var runID = UUID()
    private var startOffset = 0
    private var sessionStart = 0
    private var attempted = 0
    private var failures = 0
    private var draining = false
    private var interruption: Error?
    var onAlert: (@MainActor (Alert) -> Void)?

    init(meeting: Meeting, store: DraftStore, mic: Microphone, rotateAfterMs: Int = 55 * 60 * 1000,
         retryDelay: Duration = .seconds(1)) {
        self.meeting = meeting
        self.store = store
        self.mic = mic
        self.rotateAfterMs = rotateAfterMs
        self.retryDelay = retryDelay
        elapsed = meeting.durationMs
        elapsedSeconds = meeting.durationMs / 1000
    }

    func start(connect: @escaping @MainActor () async throws -> RealtimeStream) {
        guard phase == .idle else { return }
        phase = .connecting
        notice = nil
        microphoneDenied = false
        droppedAudio = false
        interruption = nil
        self.connect = connect
        startOffset = meeting.durationMs
        failures = 0
        open()
    }

    private func open(after delay: Duration = .zero) {
        guard let connect else { return }
        opener = Task {
            do {
                try Task.checkCancellation()
                if phase == .connecting {
                    try await mic.authorize()
                    try Task.checkCancellation()
                    watch()
                }
                try await Task.sleep(for: delay)
                try Task.checkCancellation()
                deadline = .now.advanced(by: .seconds(10))
                let stream = try await connect()
                if Task.isCancelled { stream.close(); return }
                socket = stream
                let first = try await stream.receive()
                try Task.checkCancellation()
                do { try first.validateSession() }
                catch { throw phase == .connecting ? error : TranscriptionError.stream }
                deadline = nil
                if phase == .connecting { try startMic() }
                if let replay, audio.sent <= replay.start {
                    prefix = replay.confirmed
                } else {
                    if let replay {
                        audio.discard(through: replay.end)
                        audio.rewind()
                        self.replay = nil
                    }
                    prefix = meeting.annotatedTranscript
                }
                sessionStart = audio.sent
                attempted = sessionStart
                transcript = Transcript(offset: startOffset + sessionStart / AudioWindow.samplesPerMs)
                updateLink()
                opener = nil
                listen(stream)
                pump()
            } catch {
                if !Task.isCancelled { failed(error) }
            }
        }
    }

    private func startMic() throws {
        let id = runID
        let frames = try mic.start { [weak self] error in
            guard let self, self.runID == id, self.phase == .live else { return }
            self.endCapture(error)
        }
        if meeting.durationMs == 0 { meeting.startedAt = Date() }
        meeting.summary = nil
        if meeting.interrupted { meeting.mayHaveGaps = true }
        meeting.interrupted = true
        phase = .live
        lastAudio = .now
        checkpoint()
        capture = Task {
            for await pcm in frames {
                guard !Task.isCancelled else { return }
                lastAudio = .now
                inputLevel = AudioWindow.level(pcm)
                let overflow = audio.append(pcm)
                updateBuffer()
                elapsed = startOffset + audio.captured / AudioWindow.samplesPerMs
                if elapsed / 1000 != elapsedSeconds { elapsedSeconds = elapsed / 1000 }
                if overflow && audio.oldest > attempted {
                    if !droppedAudio { onAlert?(.audioLost) }
                    droppedAudio = true
                    meeting.mayHaveGaps = true
                    if receiver != nil {
                        failed(TranscriptionError.backlog)
                        if Task.isCancelled { return }
                    }
                }
                if lastCheckpoint.duration(to: .now) >= .seconds(3) { checkpoint() }
                pump()
            }
            guard !Task.isCancelled else { return }
            capture = nil
            if phase == .live { endCapture(MicError.interrupted) }
            if phase == .finishing { pump() }
        }
    }

    private func listen(_ stream: RealtimeStream) {
        receiver = Task {
            do {
                while !Task.isCancelled {
                    let event = try await stream.receive()
                    try Task.checkCancellation()
                    try receive(event)
                    if transcript.done { return }
                }
            } catch {
                if !Task.isCancelled { failed(error) }
            }
        }
        heartbeat = Task {
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(4))
                    pingDeadline = .now.advanced(by: .seconds(5))
                    try await stream.ping()
                    try Task.checkCancellation()
                    pingDeadline = nil
                }
            } catch {
                if !Task.isCancelled { failed(error) }
            }
        }
    }

    private func receive(_ event: Event) throws {
        if event.type == "transcript.done" && !draining { throw TranscriptionError.stream }
        guard try transcript.apply(event) else { return }
        if event.is_final == true, event.duration != nil {
            let through = sessionStart + transcript.confirmedThrough * AudioWindow.samplesPerMs
            audio.discard(through: min(through, audio.sent))
        }
        let firstInterim = meeting.interim == nil && transcript.interimText != nil
        let text = transcript.text
        if !text.isEmpty {
            meeting.transcript = joined(text)
            meeting.interim = transcript.interimText
            replay = transcript.interimStart.map {
                let start = ($0 - startOffset) * AudioWindow.samplesPerMs
                let end = transcript.interimEnd.map { ($0 - startOffset) * AudioWindow.samplesPerMs } ?? audio.sent
                return (start, min(end, audio.sent), joined(transcript.confirmedText))
            }
        }
        if firstInterim || event.is_final == true || transcript.done || lastCheckpoint.duration(to: .now) >= .seconds(1) {
            checkpoint()
        }
    }

    private func joined(_ text: String) -> String {
        [prefix, text].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func updateBuffer() {
        let seconds = (audio.pendingMs + 999) / 1000
        if seconds != bufferedSeconds { bufferedSeconds = seconds }
    }

    private func updateLink() {
        updateBuffer()
        if audio.pendingMs <= 250 {
            link = .streaming
        } else {
            link = link == .reconnecting || link == .catchingUp ? .catchingUp : .buffering
        }
    }

    private func pump() {
        guard sender == nil, let socket, let receiver else { return }
        sender = Task {
            do {
                while let frame = audio.next {
                    try Task.checkCancellation()
                    if frame.start - sessionStart >= rotateAfterMs * AudioWindow.samplesPerMs, phase == .live {
                        link = .rotating
                        break
                    }
                    attempted = frame.end
                    let sending = ContinuousClock.now
                    deadline = sending.advanced(by: .seconds(10))
                    try await socket.append(frame.pcm)
                    try Task.checkCancellation()
                    deadline = nil
                    audio.advance(past: frame)
                    if audio.sent - sessionStart >= 10_000 * AudioWindow.samplesPerMs { failures = 0 }
                    updateLink()
                    if link != .streaming {
                        let pace = (frame.end - frame.start) / (2 * AudioWindow.samplesPerMs)
                        try await Task.sleep(until: sending.advanced(by: .milliseconds(pace)), clock: .continuous)
                    }
                }
                try Task.checkCancellation()
                if link == .rotating || (phase == .finishing && capture == nil) {
                    draining = true
                    heartbeat?.cancel()
                    pingDeadline = nil
                    deadline = .now.advanced(by: .seconds(10))
                    try await socket.endAudio()
                    await receiver.value
                    try Task.checkCancellation()
                    guard transcript.done else { throw TranscriptionError.stream }
                    audio.discard(through: audio.sent)
                    replay = nil
                    disconnect()
                    if phase == .finishing && audio.next == nil { finish(nil) } else { open() }
                } else {
                    sender = nil
                }
            } catch {
                if !Task.isCancelled { failed(error) }
            }
        }
    }

    private func watch() {
        watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if phase == .live, lastAudio.duration(to: .now) > .seconds(5) {
                    endCapture(MicError.interrupted)
                } else if [deadline, pingDeadline, stopDeadline].compactMap({ $0 }).contains(where: { $0 < .now }) {
                    failed(TranscriptionError.timeout)
                }
            }
        }
    }

    private func failed(_ error: Error) {
        guard phase == .live, error as? TranscriptionError != .configuration else {
            finish(error)
            return
        }
        if receiver != nil {
            meeting.mayHaveGaps = true
            audio.rewind()
            updateBuffer()
        }
        disconnect()
        link = .reconnecting
        checkpoint()
        open(after: retryDelay * (1 << failures))
        failures = min(3, failures + 1)
    }

    func stop() {
        switch phase {
        case .connecting: finish(nil)
        case .live: endCapture(nil)
        case .idle, .finishing: break
        }
    }

    private func endCapture(_ error: Error?) {
        if error != nil { onAlert?(.stopped) }
        guard link != .reconnecting, link != .catchingUp else {
            finish(error ?? TranscriptionError.stream)
            return
        }
        interruption = error
        phase = .finishing
        stopDeadline = .now.advanced(by: .seconds(5))
        mic.stop()
        checkpoint()
    }

    private func disconnect() {
        opener?.cancel()
        opener = nil
        receiver?.cancel()
        receiver = nil
        sender?.cancel()
        sender = nil
        heartbeat?.cancel()
        heartbeat = nil
        socket?.close()
        socket = nil
        deadline = nil
        pingDeadline = nil
        draining = false
    }

    private func finish(_ error: Error?) {
        let error = interruption ?? error
        if phase == .connecting, let error, error as? MicError != .denied { onAlert?(.stopped) }
        interruption = nil
        runID = UUID()
        capture?.cancel()
        capture = nil
        watchdog?.cancel()
        watchdog = nil
        disconnect()
        connect = nil
        mic.stop()
        stopDeadline = nil
        replay = nil
        audio = AudioWindow()
        inputLevel = 0
        bufferedSeconds = 0
        link = .streaming
        notice = error.map(Self.explain)
        microphoneDenied = error as? MicError == .denied
        if phase == .live || phase == .finishing {
            meeting.interrupted = error != nil
            if error != nil { meeting.mayHaveGaps = true }
            checkpoint()
        }
        phase = .idle
    }

    private static func explain(_ error: Error) -> String {
        switch error {
        case MicError.denied: "Microphone access is off. Allow it in iPhone Settings."
        case MicError.interrupted: "Recording interrupted. Check your microphone and continue when ready."
        case MicError.routeChanged: "Audio input changed. Check your microphone and continue recording when ready."
        case is MicError: "Recording couldn’t start. Check your microphone."
        case TranscriptionError.configuration: "xAI transcription couldn’t start. Check your xAI key in Settings."
        case TranscriptionError.timeout: "Transcription timed out. The last words may be missing."
        case is TranscriptionError: "Transcription stopped. The last words may be missing."
        default: "Transcription unavailable. Check your connection and xAI key."
        }
    }

    func checkpoint() {
        meeting.durationMs = elapsed
        lastCheckpoint = .now
        do {
            try store.save(meeting)
            storageError = false
        } catch {
            storageError = true
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    func previewCapture(offline: Bool) {
        phase = .live
        link = offline ? .reconnecting : .streaming
        inputLevel = 6
        bufferedSeconds = offline ? 9 : 0
    }

    func previewDeniedPermission() {
        microphoneDenied = true
        notice = Self.explain(MicError.denied)
    }
    #endif
}
