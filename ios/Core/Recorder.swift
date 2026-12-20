import Foundation
import Observation

enum MicError: Error {
    case denied, unavailable, interrupted
}

@MainActor
protocol Microphone: AnyObject {
    func authorize() async throws
    func start(onFailure: @escaping @MainActor @Sendable (Error) -> Void) throws -> AsyncStream<Data>
    func stop()
}

@Observable @MainActor
final class Recorder {
    enum Phase { case idle, connecting, live, finishing }
    private(set) var phase = Phase.idle
    var meeting: Meeting
    private(set) var notice: String?
    private(set) var storageError = false
    private(set) var renewing = false
    private(set) var elapsed: Int

    private let store: DraftStore
    private let mic: Microphone
    private let rotateAfterMs: Int
    private var socket: RealtimeStream?
    private var sender: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var transcript = Transcript(offset: 0)
    private var prefix = ""
    private var lastProgress = ContinuousClock.now
    private var lastCheckpoint = ContinuousClock.now
    private var runID = UUID()
    private var startOffset = 0
    private var samples = 0
    private var didStart = false
    private var waitingForAudio = false
    private var draining = false

    init(meeting: Meeting, store: DraftStore, mic: Microphone, rotateAfterMs: Int = 55 * 60 * 1000) {
        self.meeting = meeting
        self.store = store
        self.mic = mic
        self.rotateAfterMs = rotateAfterMs
        elapsed = meeting.durationMs
    }

    func start(connect: @escaping @MainActor () async throws -> RealtimeStream) {
        guard phase == .idle else { return }
        phase = .connecting
        notice = nil
        didStart = false
        let id = UUID()
        runID = id
        sender = Task { [self] in
            do {
                try await mic.authorize()
                try Task.checkCancellation()
                watch(id)
                try await open(connect)
                try Task.checkCancellation()
                let frames = try mic.start { [weak self] error in
                    guard let self, self.runID == id else { return }
                    self.finish(error)
                }
                didStart = true
                if meeting.durationMs == 0 { meeting.startedAt = Date() }
                startOffset = meeting.durationMs
                samples = 0
                meeting.summary = nil
                meeting.interrupted = true
                phase = .live
                checkpoint()
                waitingForAudio = true
                for await pcm in frames {
                    try Task.checkCancellation()
                    waitingForAudio = false
                    if elapsed - transcript.offset >= rotateAfterMs, phase == .live {
                        renewing = true
                        try await drain()
                        disconnect()
                        try await open(connect)
                        renewing = false
                    }
                    guard let socket else { throw TranscriptionError.stream }
                    try await socket.append(pcm)
                    try Task.checkCancellation()
                    lastProgress = .now
                    samples += pcm.count / 2
                    elapsed = startOffset + samples / 24
                    if lastCheckpoint.duration(to: .now) >= .seconds(3) { checkpoint() }
                    waitingForAudio = true
                }
                try Task.checkCancellation()
                waitingForAudio = false
                try await drain()
                finish(nil)
            } catch {
                if runID == id { finish(error) }
            }
        }
    }

    private func open(_ connect: @MainActor () async throws -> RealtimeStream) async throws {
        lastProgress = .now
        let stream = try await connect()
        if Task.isCancelled { stream.close(); throw CancellationError() }
        socket = stream
        let first = try await stream.receive()
        try Task.checkCancellation()
        try first.validateSession()
        lastProgress = .now
        prefix = meeting.transcript
        transcript = Transcript(offset: elapsed)
        draining = false
        receiver = Task {
            do {
                while !Task.isCancelled {
                    let event = try await stream.receive()
                    try Task.checkCancellation()
                    if event.type == "transcript.done" && !draining {
                        throw TranscriptionError.stream
                    }
                    try transcript.apply(event)
                    meeting.transcript = [prefix, transcript.text].filter { !$0.isEmpty }.joined(separator: "\n")
                    if event.is_final == true || transcript.done { checkpoint() }
                    if transcript.done { return }
                }
            } catch {
                if !Task.isCancelled { finish(error) }
            }
        }
    }

    private func watch(_ id: UUID) {
        lastProgress = .now
        watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, runID == id else { return }
                if waitingForAudio, lastProgress.duration(to: .now) > .seconds(5) {
                    finish(MicError.interrupted)
                    return
                } else if lastProgress.duration(to: .now) > .seconds(30) {
                    finish(TranscriptionError.timeout)
                    return
                }
            }
        }
    }

    private func drain() async throws {
        guard let socket, let receiver else { throw TranscriptionError.stream }
        draining = true
        lastProgress = .now
        try await socket.endAudio()
        await receiver.value
        try Task.checkCancellation()
        guard transcript.done else { throw TranscriptionError.stream }
    }

    func stop() {
        switch phase {
        case .connecting: finish(nil)
        case .live:
            phase = .finishing
            checkpoint()
            mic.stop()
        case .idle, .finishing: break
        }
    }

    private func disconnect() {
        receiver?.cancel()
        receiver = nil
        socket?.close()
        socket = nil
    }

    private func finish(_ error: Error?) {
        runID = UUID()
        sender?.cancel()
        sender = nil
        watchdog?.cancel()
        watchdog = nil
        disconnect()
        mic.stop()
        waitingForAudio = false
        renewing = false
        phase = .idle
        notice = error.map(Self.explain)
        if didStart {
            meeting.interrupted = error != nil
            checkpoint()
        }
        didStart = false
    }

    private static func explain(_ error: Error) -> String {
        switch error {
        case MicError.denied: "Microphone access is off. Allow it in iPhone Settings."
        case MicError.interrupted: "Recording interrupted. Check your microphone and continue when ready."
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
}
