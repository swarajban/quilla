import AVFoundation
import Foundation

/// Live transcription over xAI's WebSocket STT during a meeting, so the
/// transcript is (nearly) done when the meeting ends. One connection per
/// audio track; locked (`is_final`) events are appended to
/// `transcript.streaming.jsonl` in the session folder and merged into the
/// canonical transcript.json on stop. The local recordings stay the source
/// of truth: if streaming fails outright, the coordinator falls back to
/// today's batch path, and reconnect gaps are batch-filled from the files.
///
/// JSONL line shapes (timestamps are seconds, relative to the track's start):
///   {"track":"mic.caf","base":12.3,"words":[{"text":..,"start":..,"end":..}]}
///   {"track":"mic.caf","gap":[120.5, 131.8]}
final class StreamingSession: @unchecked Sendable {

    /// Speech detector threshold on int16 RMS — comfortably above room noise,
    /// well below near-mic speech.
    static let speechRMS: Double = 400

    private let dir: URL
    private let meet: Bool
    private let previousVoices: Int
    private let canStream: @Sendable () -> Bool
    private let queue = DispatchQueue(label: "com.swarajban.quill.streaming")
    private let lock = NSLock()
    private var clients: [String: StreamingSttClient] = [:]
    private var rateSources: [String: () -> Int] = [:]
    private var jsonl: FileHandle?
    /// Seconds of audio each track has delivered since speech was last heard
    /// on it. Counted in audio, not on the wall clock: while the Mac sleeps
    /// no audio arrives, so a closed lid is not five minutes of silence.
    private var quietSeconds: [String: Double] = [:]
    private var closed = false
    /// In-memory copy of locked words per track — the live transcript view
    /// reads this; the JSONL stays the durable record.
    private var words: [String: [TimedWord]] = [:]

    init(dir: URL, meet: Bool, previousVoices: Int, canStream: @escaping @Sendable () -> Bool) {
        self.dir = dir
        self.meet = meet
        self.previousVoices = previousVoices
        self.canStream = canStream
    }

    /// Open the JSONL for appending (created on first use). Called once per
    /// session lifetime; safe to call again on resume.
    private func openLogLocked() -> FileHandle? {
        if let jsonl { return jsonl }
        let url = dir.appendingPathComponent("transcript.streaming.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        // A resumed meeting appends to the earlier leg's log. If that one
        // ended mid-line, start on a fresh line so the new records parse.
        let torn = Self.endsMidLine(url)
        jsonl = try? FileHandle(forWritingTo: url)
        _ = try? jsonl?.seekToEnd()
        if torn { try? jsonl?.write(contentsOf: Data([0x0a])) }
        return jsonl
    }

    static func endsMidLine(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0, (try? handle.seek(toOffset: size - 1)) != nil,
              let last = try? handle.read(upToCount: 1) else { return false }
        return last != Data([0x0a])
    }

    /// One write per record, so a record is on disk whole or not at all, and
    /// a failed write (disk full) is an error to skip rather than an
    /// exception that ends the recording.
    private func append(_ data: Data?) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let handle = openLogLocked(), let data
        else { return }
        try? handle.write(contentsOf: data + [0x0a])
    }

    /// Wire a track into the stream. Returns the sink the recorder feeds with
    /// pcm16le buffers. The sample rate is only known once the recorder's
    /// engine/tap is up, so the client is created lazily on the first buffer.
    func attach(track: String, sampleRate: @escaping @Sendable () -> Int) -> (Data) -> Void {
        lock.lock()
        rateSources[track] = sampleRate
        quietSeconds[track] = 0
        lock.unlock()
        return { [weak self] data in
            guard let self else { return }
            queue.async {
                guard self.canStream() else { return }
                self.heard(data, track: track, sampleRate: sampleRate())
                self.client(for: track)?.send(data)
            }
        }
    }

    /// Client lookup/creation — always called on `queue`.
    private func client(for track: String) -> StreamingSttClient? {
        lock.lock()
        if closed { lock.unlock(); return nil }
        if let existing = clients[track] { lock.unlock(); return existing }
        let rate = rateSources[track]?() ?? 0
        lock.unlock()
        // Recorder hasn't produced its format yet — drop this buffer, the
        // next one will connect.
        guard rate > 0 else { return nil }

        let client = StreamingSttClient(sampleRate: rate, diarize: meet && track.hasPrefix("system."))
        client.onLocked = { [weak self] base, words in
            self?.locked(words, base: base, track: track)
        }
        client.onGap = { [weak self] from, to in
            self?.append(try? JSONEncoder().encode(StreamRecord(track: track, gap: [from, to])))
        }
        client.onFinished = { [weak self] in
            self?.append(try? JSONEncoder().encode(StreamRecord(track: track, finished: true)))
        }
        lock.lock()
        if closed { lock.unlock(); return nil }
        clients[track] = client
        lock.unlock()
        client.start()
        return client
    }

    /// The provider confirmed words for `track`. Words are speech whatever
    /// the level meter thinks: a quiet room or a far microphone must not
    /// look idle while people are being transcribed.
    func locked(_ words: [TimedWord], base: Double, track: String) {
        lock.lock()
        self.words[track, default: []].append(contentsOf: words.map { $0.shifted(by: base) })
        if !words.isEmpty { quietSeconds[track] = 0 }
        lock.unlock()
        append(try? JSONEncoder().encode(StreamRecord(track: track, base: base, words: words)))
    }

    /// One buffer of pcm16le audio arrived for `track`: loud enough to be
    /// speech resets its quiet time, anything else adds the buffer's length.
    func heard(_ data: Data, track: String, sampleRate: Int) {
        let loud = Self.rms(data) > Self.speechRMS
        lock.lock()
        defer { lock.unlock() }
        if loud {
            quietSeconds[track] = 0
        } else if sampleRate > 0 {
            quietSeconds[track, default: 0] += Double(data.count / 2) / Double(sampleRate)
        }
    }

    /// RMS over pcm16le samples.
    static func rms(_ data: Data) -> Double {
        var sumSquares = 0.0
        var count = 0
        data.withUnsafeBytes { raw in
            guard let samples = raw.bindMemory(to: Int16.self).baseAddress else { return }
            count = raw.count / 2
            guard count > 0 else { return }
            // Stride to ~8k samples per buffer — plenty for an energy estimate.
            let step = max(1, count / 8192)
            var i = 0
            while i < count {
                let s = Double(samples[i])
                sumSquares += s * s
                i += step
            }
            count = (count + step - 1) / step
        }
        return count > 0 ? (sumSquares / Double(count)).squareRoot() : 0
    }

    /// Seconds of audio since the most recent speech on ANY track (how long
    /// both have been silent) — the idle signal for the menu blink and
    /// auto-stop. Nil when no tracks are attached.
    var idleSeconds: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return quietSeconds.values.min()
    }

    /// How many words are locked so far; live views rebuild only when it grows.
    var lockedWordCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return words.values.reduce(0) { $0 + $1.count }
    }

    /// Live transcript snapshot for the floating panel: locked words run
    /// through the same segmentizer as the final transcript, merged across
    /// tracks by (track-relative) time. Track start offsets (~tens of ms)
    /// are ignored — fine for a preview, exact in the final artifact.
    func liveSegments() -> [(speaker: String, start: Double, text: String)] {
        lock.lock()
        let snapshot = words
        lock.unlock()
        var all: [(speaker: String, start: Double, text: String)] = []
        var labels = VoiceLabels(previous: previousVoices)
        for (track, trackWords) in snapshot {
            for segment in Segmentizer.segments(from: trackWords) {
                let speaker = track.hasPrefix("mic") ? "me" :
                    meet ? Transcript.remote(labels.number(for: segment.voice)) : "them"
                all.append((speaker, segment.start, segment.text))
            }
        }
        return all.sorted { $0.start < $1.start }
    }

    /// Short menu status: "live", "reconnecting", or "offline".
    var stateDescription: String {
        lock.lock()
        defer { lock.unlock() }
        let states = clients.values.map { $0.state }
        if states.isEmpty { return "off" }
        if states.allSatisfy({ $0 == .live }) { return "live" }
        if states.contains(.live) { return "degraded" }
        return "reconnecting…"
    }

    /// Flush remaining audio, collect final events, close connections.
    /// Must finish before the coordinator reads the JSONL. The log stays open
    /// until the drain completes so final locked events are persisted.
    func finish() async {
        let all = queue.sync { allClients() }
        await withTaskGroup(of: Void.self) { group in
            for client in all {
                group.addTask { await client.finish() }
            }
        }
        closeLog()
    }

    func cancel() {
        closeLog()
        for client in allClients() { client.cancel() }
    }

    private func allClients() -> [StreamingSttClient] {
        lock.lock()
        defer { lock.unlock() }
        return Array(clients.values)
    }

    private func closeLog() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        try? jsonl?.close()
        jsonl = nil
    }
}

struct StreamRecord: Codable {
    let track: String
    var base: Double?
    var words: [TimedWord]?
    var gap: [Double]?
    var finished: Bool?
}

/// Picks the new words out of each final event of one connection. The
/// provider restates earlier words in later events, so a word is taken once,
/// recognized by what it is (text and timing) rather than by where the last
/// event ended: neighbouring words whose times overlap, zero-length words and
/// one bad timestamp must not cost a word or stall the stream.
struct LockedWords {
    private struct Key: Hashable {
        let text: String
        let start: Int
        let end: Int
    }

    private let scope: UUID?
    private var seen = Set<Key>()
    private var recent = [XAIWord]()
    /// End of the latest word taken, in seconds since this connection opened.
    private(set) var consumedEnd = 0.0

    /// A restated word may come back with its times nudged.
    static let sameWordSlack = 0.25
    /// A word this far behind the newest one is a restatement, whatever its times.
    static let staleAfter = 5.0

    init(diarize: Bool) {
        scope = diarize ? UUID() : nil
    }

    /// `limit` is how much audio this connection has been sent, in seconds:
    /// no word can end after it.
    mutating func take(_ words: [XAIWord], limit: Double? = nil) -> [TimedWord] {
        var delta = [TimedWord]()
        // Fixed for this event: where earlier events ended and what they held.
        let horizon = consumedEnd
        let earlier = recent
        for word in words {
            guard word.start.isFinite, word.end.isFinite, word.start >= 0 else { continue }
            var end = max(word.start, word.end)
            if let limit, end > max(limit, word.start) { end = max(limit, word.start) }
            let key = Key(text: word.text, start: Int((word.start * 1000).rounded()), end: Int((end * 1000).rounded()))
            guard !seen.contains(key) else { continue }
            // A word that starts where earlier events ended is new, however
            // close it sits to a same-sounding neighbour ("I I think",
            // "0 0 7"). Only a word reaching back behind that point can be a
            // restatement: of an earlier event's word with its times nudged,
            // or of something long gone.
            if word.start < horizon {
                guard end >= horizon - Self.staleAfter,
                      !earlier.contains(where: {
                          $0.text == word.text && abs($0.start - word.start) < Self.sameWordSlack
                              && abs($0.end - end) < Self.sameWordSlack
                      }) else { continue }
            }
            seen.insert(key)
            var timed = word.timed(scope: scope)
            timed.end = end
            delta.append(timed)
            recent.append(XAIWord(text: word.text, start: word.start, end: end, speaker: word.speaker))
            consumedEnd = max(consumedEnd, end)
        }
        if recent.count > 400 { recent.removeFirst(recent.count - 200) }
        return delta
    }
}

struct StreamTimeline {
    private(set) var base = 0.0
    private(set) var disconnectedFrom: Double?

    mutating func dropped(at position: Double, locked: LockedWords) {
        if disconnectedFrom == nil {
            disconnectedFrom = min(position, base + locked.consumedEnd)
        }
    }

    mutating func opened(at start: Double, first: Bool) -> Range<Double>? {
        let from = first ? 0 : disconnectedFrom
        base = start
        disconnectedFrom = nil
        guard let from, from < start else { return nil }
        return from..<start
    }
}

/// One track's WebSocket connection to xAI streaming STT, with reconnect and
/// gap tracking. Audio position (`position`) advances with every buffer the
/// recorder hands us — sent or not — so it always matches the track file's
/// timeline. On reconnect we do NOT re-send the gap (that would compress the
/// timeline); the gap is reported and batch-filled from the recording later.
///
/// The socket is only `.live` after `didOpen` — resume() is not writable yet.
/// Audio that arrives during the handshake is buffered and flushed on open
/// so dictation does not lose the first seconds of a press-to-talk hold.
final class StreamingSttClient: @unchecked Sendable {

    enum State { case connecting, live, reconnecting, closed }

    /// (connection-relative base, locked words) — add base + word.start for
    /// track-relative seconds.
    var onLocked: (Double, [TimedWord]) -> Void = { _, _ in }
    /// A span of track time (seconds) without a confirmed transcript.
    var onGap: (Double, Double) -> Void = { _, _ in }
    var onFinished: () -> Void = {}

    private let sampleRate: Int
    private let diarize: Bool
    private let socketDelegate = StreamingSocketDelegate()
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?

    private let lock = NSLock()
    private(set) var state: State = .connecting
    /// Seconds of track audio handed to us so far (sent or dropped).
    private var position = 0.0
    private var timeline = StreamTimeline()
    /// End of the word timeline already persisted from this connection.
    /// Chunk-final and utterance-final events RESTATE earlier words (probed:
    /// identical full word list in both), so only words past this mark are
    /// new — timestamp-based, robust to either cumulative or windowed events.
    private var lockedWords = LockedWords(diarize: false)
    private var backoff = 1.0
    /// When the current connection opened. A server that accepts and then
    /// errors must not reset the backoff and be retried every second.
    private var liveSince: DispatchTime?
    static let stableAfter = 30.0
    private var finishing = false
    /// The provider's final transcript arrived for the last connection.
    private var completed = false
    /// Resolved when transcript.done arrives — finish() returns immediately
    /// instead of waiting out a fixed grace period.
    private var doneContinuation: CheckedContinuation<Void, Never>?
    /// False until the first connection reaches .live — an initial connect
    /// failure gaps from t=0, not from the drop moment.
    private var everLive = false
    /// pcm16 chunks waiting for `didOpen` on the first connection. Reconnects
    /// do not flush this (that would compress the timeline).
    private var pending: [Data] = []
    private var pendingBytes = 0
    private static let maxPendingBytes = 48_000 * 2 * 15

    init(sampleRate: Int, diarize: Bool = false) {
        self.sampleRate = sampleRate
        self.diarize = diarize
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 7 * 24 * 3600
        session = URLSession(configuration: config, delegate: socketDelegate, delegateQueue: nil)
        socketDelegate.client = self
    }

    func start() { connect() }

    func cancel() {
        lock.lock()
        finishing = true
        state = .closed
        pingTimer?.cancel()
        let current = task
        lock.unlock()
        current?.cancel()
        clearDoneContinuation()
        session.invalidateAndCancel()
    }

    /// Feed pcm16le audio. Counts toward the position even while disconnected
    /// (the recorder keeps writing the track file either way). While the
    /// first socket is still opening, buffers are held and flushed on open.
    func send(_ data: Data) {
        lock.lock()
        position += Double(data.count) / (Double(sampleRate) * 2)
        if state == .live, let current = task {
            lock.unlock()
            current.send(.data(data)) { [weak self] error in
                if error != nil { self?.connectionDropped(current) }
            }
            return
        }
        if !everLive, state != .closed, !finishing {
            pending.append(data)
            pendingBytes += data.count
            while pendingBytes > Self.maxPendingBytes, !pending.isEmpty {
                let dropped = pending.removeFirst()
                pendingBytes -= dropped.count
            }
        }
        lock.unlock()
    }

    /// Signal end of audio, drain the final transcript, close. No further
    /// reconnects afterwards. Returns as soon as transcript.done lands (or a
    /// 5s safety timeout), so short dictations don't pay a fixed grace.
    func finish() async {
        let current = prepareFinish()
        // `finishing` is set, so no connection is opened after this point:
        // the session can go. Without it every client (two per meeting, one
        // per dictation) kept its URLSession and delegate for the life of
        // the process.
        defer { session.finishTasksAndInvalidate() }
        guard let current else { return }
        await withCheckedContinuation { cont in
            setDoneContinuation(cont)
            current.send(.string("{\"type\":\"audio.done\"}")) { [weak self] error in
                if error != nil { self?.clearDoneContinuation() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.clearDoneContinuation()
            }
        }
        forceClose(current)
        // The final transcript never came (timeout, or the send failed): the
        // words locked so far are still good. Mark what they do not cover as
        // a gap and the stream as finished, so only that tail is transcribed
        // again instead of the whole track.
        closeUnconfirmedTail()
    }

    /// Sync half of the above (no NSLock across awaits).
    private func closeUnconfirmedTail() {
        lock.lock()
        let unfinished = !completed
        let tail = unfinished ? Self.tail(base: timeline.base, locked: lockedWords.consumedEnd, position: position) : nil
        completed = true
        lock.unlock()
        if let tail, (tail.upperBound - tail.lowerBound) * Double(sampleRate) >= 1 {
            onGap(tail.lowerBound, tail.upperBound)
        }
        if unfinished { onFinished() }
    }

    /// The stretch of a live connection's audio that no locked word covers.
    static func tail(base: Double, locked: Double, position: Double) -> Range<Double>? {
        let from = base + max(0, locked)
        return from < position ? from..<position : nil
    }

    private func setDoneContinuation(_ cont: CheckedContinuation<Void, Never>) {
        lock.lock()
        if state == .closed { lock.unlock(); cont.resume(); return }
        doneContinuation = cont
        lock.unlock()
    }

    private func clearDoneContinuation() {
        lock.lock()
        // If the timeout won the race, the continuation was never resumed —
        // resume it now so nobody leaks.
        doneContinuation?.resume()
        doneContinuation = nil
        lock.unlock()
    }

    /// Sync half of finish() (no NSLock across awaits): stop reconnects,
    /// flush any pending disconnect gap, and hand back the live connection.
    private func prepareFinish() -> URLSessionWebSocketTask? {
        lock.lock()
        finishing = true
        pingTimer?.cancel()
        let current = state == .live ? task : nil
        // A handshake still in flight never opens usefully now — cancel it
        // so the socket and its receive loop do not linger.
        let handshake = current == nil ? task : nil
        let pendingGap = timeline.disconnectedFrom
        let end = position
        let wasClosed = state == .closed
        if current == nil && !wasClosed { state = .closed }
        // Words were locked earlier and the connection is down at stop: with
        // the tail recorded as a gap the stream's account of the track is
        // complete. A track that never connected has no account at all and
        // stays unfinished, so it is transcribed whole.
        let accounted = current == nil && everLive && !completed
        if accounted { completed = true }
        lock.unlock()
        handshake?.cancel()
        // A drop that never reconnected by stop time: the tail is a gap.
        if let from = pendingGap, (end - from) * Double(sampleRate) >= 1 {
            onGap(from, end)
        }
        if accounted { onFinished() }
        if wasClosed { return nil }
        return current
    }

    private func forceClose(_ connection: URLSessionWebSocketTask) {
        lock.lock()
        let done = state == .closed
        if !done { state = .closed }
        lock.unlock()
        if !done { connection.cancel(with: .normalClosure, reason: nil) }
    }

    // MARK: - Connection lifecycle

    static func endpoint(sampleRate: Int, language: String, terms: [String], diarize: Bool) -> URL {
        var comps = URLComponents(string: "wss://api.x.ai/v1/stt")!
        var query = [
            URLQueryItem(name: "sample_rate", value: String(sampleRate)),
            URLQueryItem(name: "encoding", value: "pcm"),
        ]
        if diarize { query.append(URLQueryItem(name: "diarize", value: "true")) }
        if !language.isEmpty {
            query.append(URLQueryItem(name: "language", value: language))
        }
        for term in terms.prefix(100) {
            query.append(URLQueryItem(name: "keyterm", value: String(term.prefix(50))))
        }
        comps.queryItems = query
        return comps.url!
    }

    private func connect() {
        lock.lock()
        if finishing { lock.unlock(); return }
        state = state == .connecting ? .connecting : .reconnecting
        lock.unlock()

        var request = URLRequest(url: Self.endpoint(
            sampleRate: sampleRate, language: Config.transcriptionLanguage(),
            terms: Config.transcriptionKeyTerms(), diarize: diarize))
        guard let key = Config.apiKey("xai"), !key.isEmpty else {
            FileHandle.standardError.write(Data("streaming: no xai API key — track stays batch\n".utf8))
            lock.lock()
            state = .closed
            finishing = true
            lock.unlock()
            session.finishTasksAndInvalidate()
            return
        }
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        lock.lock()
        // finish() can run while this reconnect builds its request.
        if finishing { lock.unlock(); return }
        let newTask = session.webSocketTask(with: request)
        task = newTask
        lockedWords = LockedWords(diarize: diarize)
        lock.unlock()
        newTask.resume()
        receiveLoop(newTask)
        // .live and ping wait for didOpen — resume() is not writable yet.
    }

    /// Socket is actually writable. First open: flush the buffered prefix.
    /// The buffer keeps only the newest `maxPendingBytes`, so the server
    /// timeline starts where the buffer starts, and older audio is a gap.
    /// Reopen: pending is already empty (cleared on drop), so the timeline
    /// starts at the current position and the disconnect span is the gap.
    fileprivate func socketDidOpen(_ connection: URLSessionWebSocketTask) {
        lock.lock()
        guard task === connection, !finishing else { lock.unlock(); return }
        let chunks = everLive ? [] : pending
        let base = max(0, position - Double(pendingBytes) / (Double(sampleRate) * 2))
        let gap = timeline.opened(at: base, first: !everLive)
        pending.removeAll()
        pendingBytes = 0
        everLive = true
        state = .live
        liveSince = .now()
        // Queue the prefix before unlocking: once the state is .live, send()
        // writes straight to the socket and must not overtake the prefix.
        // Completions run on the delegate queue (this one), so they cannot
        // take the lock while it is held here.
        for chunk in chunks {
            connection.send(.data(chunk)) { [weak self] error in
                if error != nil { self?.connectionDropped(connection) }
            }
        }
        lock.unlock()
        if let gap, (gap.upperBound - gap.lowerBound) * Double(sampleRate) >= 1 {
            onGap(gap.lowerBound, gap.upperBound)
            FileHandle.standardError.write(Data(
                String(format: "streaming: %.1fs gap will be batch-filled\n", gap.upperBound - gap.lowerBound).utf8
            ))
        }
        startPing(connection)
        FileHandle.standardError.write(Data("streaming: connected (\(sampleRate) Hz)\n".utf8))
    }

    private func receiveLoop(_ connection: URLSessionWebSocketTask) {
        Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await connection.receive()
                    guard let self else { return }
                    var text: String?
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8)
                    @unknown default: break
                    }
                    if let text { self.handleEvent(text, from: connection) }
                    // Server closes after transcript.done — receive() will
                    // throw next iteration and we exit via the catch.
                } catch {
                    self?.connectionDropped(connection)
                    return
                }
            }
        }
    }

    private struct Event: Decodable {
        let type: String
        let is_final: Bool?
        let words: [XAIWord]?
    }

    private func handleEvent(_ text: String, from connection: URLSessionWebSocketTask) {
        guard let data = text.data(using: .utf8),
              let event = try? JSONDecoder().decode(Event.self, from: data)
        else { return }

        if event.type == "error" {
            FileHandle.standardError.write(Data("streaming: provider error\n".utf8))
            connectionDropped(connection)
            return
        }
        let done = event.type == "transcript.done"
        guard done || (event.type == "transcript.partial" && event.is_final == true) else { return }
        lock.lock()
        guard task === connection, state == .live else { lock.unlock(); return }
        let base = timeline.base
        let delta = lockedWords.take(event.words ?? [], limit: position - base)
        let reconnect = done && !finishing
        if done && finishing {
            state = .closed
            completed = true
            pingTimer?.cancel()
        }
        lock.unlock()
        if !delta.isEmpty { onLocked(base, delta) }
        if reconnect { connectionDropped(connection) }
        else if done {
            onFinished()
            clearDoneContinuation()
        }
    }

    /// Only the current socket may report a drop, and only once. A dead
    /// socket fails its queued sends, its ping, and its receive at about the
    /// same moment; each failure used to schedule its own reconnect, and
    /// those reconnects cancelled each other's sockets and multiplied until
    /// concurrent connect() calls crashed the process mid-meeting.
    private func connectionDropped(_ connection: URLSessionWebSocketTask) {
        lock.lock()
        if finishing || state == .closed || connection !== task { lock.unlock(); return }
        task = nil
        timeline.dropped(at: position, locked: lockedWords)
        state = .reconnecting
        pingTimer?.cancel()
        // Reconnects must not flush pending (compresses the timeline). Keep
        // the first-open prefix so a failed handshake can retry with it.
        if everLive {
            pending.removeAll()
            pendingBytes = 0
        }
        if let liveSince, Self.stable(since: liveSince) { backoff = 1.0 }
        liveSince = nil
        let delay = backoff
        backoff = min(backoff * 2, 15)
        lock.unlock()
        connection.cancel()

        FileHandle.standardError.write(Data(
            String(format: "streaming: connection lost — reconnecting in %.0fs\n", delay).utf8
        ))
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.connect()
        }
    }

    static func stable(since opened: DispatchTime, now: DispatchTime = .now()) -> Bool {
        now.uptimeNanoseconds >= opened.uptimeNanoseconds
            && Double(now.uptimeNanoseconds - opened.uptimeNanoseconds) / 1e9 >= stableAfter
    }

    /// Ping every 30s so a silently-dead connection (network drop without a
    /// close frame) is detected instead of swallowing the rest of the meeting.
    private func startPing(_ connection: URLSessionWebSocketTask) {
        lock.lock()
        defer { lock.unlock() }
        // A drop or finish() can land between didOpen and here.
        guard task === connection, state == .live, !finishing else { return }
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self, weak connection] in
            guard let connection else { return }
            connection.sendPing { [weak self] error in
                if error != nil { self?.connectionDropped(connection) }
            }
        }
        timer.resume()
        pingTimer = timer
    }
}

/// Marks the STT socket live only once URLSession says it is open. Weak
/// back to the client so the session/delegate cycle does not leak.
private final class StreamingSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    weak var client: StreamingSttClient?

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol _: String?
    ) {
        client?.socketDidOpen(webSocketTask)
    }
}
