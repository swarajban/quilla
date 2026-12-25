import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct LibraryMeeting: Decodable {
    let id: UUID
    let destination: URL
    let title: String

    var metadata: [String: String] {
        ["id": id.uuidString.lowercased(), "destination": destination.absoluteString, "title": title]
    }

    static func resuming(in dir: URL, config: LibraryConfig) -> Self? {
        guard let destination = config.destination,
              let meeting = try? Metadata.read(dir).library,
              meeting.destination == destination else { return nil }
        return meeting
    }
}

private struct Metadata: Decodable {
    let started: Date
    let duration_seconds: Int
    let library: LibraryMeeting?
    let recordingRevision: UUID?
    /// False for a meeting recorded with transcription off, and for one whose
    /// engine pin is present but null, not a string or unknown: neither is
    /// ever uploaded. A meeting from before pins existed has no such key.
    let mayUpload: Bool

    private enum Keys: String, CodingKey {
        case started, duration_seconds, library, recordingRevision, transcription_policy
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        started = try values.decode(Date.self, forKey: .started)
        duration_seconds = try values.decode(Int.self, forKey: .duration_seconds)
        library = try values.decodeIfPresent(LibraryMeeting.self, forKey: .library)
        recordingRevision = try values.decodeIfPresent(UUID.self, forKey: .recordingRevision)
        if values.contains(.transcription_policy) {
            let pin = try? values.decode(String.self, forKey: .transcription_policy)
            mayUpload = pin == "xai" || pin == "parakeet"
        } else {
            mayUpload = true
        }
    }

    static func read(_ dir: URL) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: Data(contentsOf: dir.appendingPathComponent("meta.json")))
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

actor LibrarySync {
    /// Told when an upload becomes outstanding and when it no longer is, so
    /// whoever owns this worker can retry after a relaunch without scanning
    /// the recordings folder.
    struct Tracking: Sendable {
        var pending: @Sendable (URL) -> Void = { _ in }
        var settled: @Sendable (URL) -> Void = { _ in }
        var title: @Sendable (URL, Date) -> String? = { _, _ in nil }
    }

    /// What to do after one attempt, from its HTTP status (nil: no response).
    enum Outcome: Equatable {
        case done, retry, stop

        init(status: Int?) {
            switch status {
            case .some(200..<300): self = .done
            // Offline, timeouts, rate limits and server trouble pass.
            case nil, .some(408), .some(429), .some(500...): self = .retry
            // A rejected token or request will be rejected again: sending the
            // whole meeting every few minutes helps nobody.
            default: self = .stop
            }
        }
    }

    private struct Receipt: Codable {
        enum State: String, Codable { case pending, synced, empty }
        let revision: UUID
        var state: State
        var failure: String?
        /// A rename still to be sent for a meeting that is already uploaded.
        var title: String?

        var outstanding: Bool { state == .pending || (state == .synced && title != nil) }

        static func read(_ dir: URL) -> Self? {
            let file = dir.appendingPathComponent("library-sync.json")
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }

        func write(_ dir: URL) {
            do {
                try JSONEncoder().encode(self)
                    .write(to: dir.appendingPathComponent("library-sync.json"), options: .atomic)
            } catch {
                FileHandle.standardError.write(Data("library: couldn't save sync state\n".utf8))
            }
        }
    }

    private let config: @Sendable () -> LibraryConfig
    private let send: @Sendable (URLRequest) async throws -> Int
    private var queue: [URL] = []
    private var publishing = Set<String>()
    private nonisolated let active = Mutex(false)
    nonisolated var isSending: Bool { active.withLock { $0 } }
    private var draining = false {
        didSet { active.withLock { $0 = draining } }
    }
    private var retries: [URL: Task<Void, Never>] = [:]
    private var attempts: [URL: Int] = [:]
    /// Uploads the server refused. They are not retried on a timer, but the
    /// next upload that succeeds (a fixed token, a server back in order)
    /// gives each of them one more try.
    private var stopped = Set<URL>()
    private let retryDelay: Duration
    private let tracking: Tracking
    static let longestRetryDelay = Duration.seconds(1800)

    /// The wait before retry number `attempt` (0 first): doubles from `base`
    /// and stops growing at half an hour.
    static func delay(base: Duration, attempt: Int) -> Duration {
        min(base * (1 << min(max(attempt, 0), 10)), max(base, longestRetryDelay))
    }

    init(
        config: @escaping @Sendable () -> LibraryConfig = Config.library,
        retryDelay: Duration = .seconds(30),
        tracking: Tracking = Tracking(),
        send: @escaping @Sendable (URLRequest) async throws -> Int = LibrarySync.upload
    ) {
        self.config = config
        self.retryDelay = retryDelay
        self.tracking = tracking
        self.send = send
    }

    private static func upload(_ request: URLRequest) async throws -> Int {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return http.statusCode
    }

    static func status(in root: URL, destination: URL) -> String {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) else { return "library: can't read recordings folder" }
        var synced = 0, pending = 0, failed = 0
        for dir in entries {
            guard let receipt = Receipt.read(dir),
                  let meeting = try? Metadata.read(dir).library,
                  meeting.destination == destination else { continue }
            switch receipt.state {
            case .synced: synced += 1
            case .empty: break
            case .pending:
                pending += 1
                if receipt.failure != nil { failed += 1 }
            }
            if receipt.state == .synced, receipt.title != nil { pending += 1 }
        }
        var report = "library: \(synced) synced, \(pending) pending"
        if failed > 0 { report += " (\(failed) failed; see library-sync.json in the recording folder)" }
        return report
    }

    func prepare(_ dir: URL) {
        guard LibraryMeeting.resuming(in: dir, config: config()) != nil else { return }
        queue.removeAll { $0 == dir }
        retries.removeValue(forKey: dir)?.cancel()
        attempts[dir] = nil
        stopped.remove(dir)
        Receipt(revision: UUID(), state: .pending).write(dir)
        tracking.pending(dir)
    }

    /// The user renamed this meeting. Only the title is sent, and only for a
    /// meeting whose upload already succeeded to the destination still
    /// configured: a rename never enrolls or uploads a meeting. One that is
    /// still waiting to upload simply carries its current title when it goes.
    func rename(_ dir: URL, to title: String) {
        guard CaptureMarker.state(in: dir) == .clear,
              let metadata = try? Metadata.read(dir), metadata.mayUpload,
              let meeting = metadata.library, meeting.destination == config().destination,
              var receipt = Receipt.read(dir), receipt.state == .synced else { return }
        let title = Self.title(tracking.title(dir, metadata.started) ?? title)
        guard !title.isEmpty else { return }
        receipt.title = title
        receipt.failure = nil
        receipt.write(dir)
        attempts[dir] = nil
        tracking.pending(dir)
        enqueue(dir)
    }

    func summaryChanged(_ dir: URL, revision: UUID?) {
        guard CaptureMarker.state(in: dir) == .clear,
              let meta = try? Metadata.read(dir), meta.mayUpload, meta.recordingRevision == revision,
              LibraryMeeting.resuming(in: dir, config: config()) != nil else { return }
        prepare(dir)
        enqueue(dir)
    }

    func beginPublication(_ transcript: Transcript, in dir: URL, metadata: Data) throws -> Bool {
        guard CaptureMarker.state(in: dir) == .clear,
              try Data(contentsOf: dir.appendingPathComponent("meta.json")) == metadata else { return false }
        if transcript.unreadableTracks != nil, ["transcript.json", "transcript.md", "transcript.previous.json"].contains(where: {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }) { throw CocoaError(.fileWriteFileExists) }
        let previous = Receipt.read(dir)
        prepare(dir)
        do {
            try transcript.write(to: dir, replacing: transcript.unreadableTracks == nil)
        } catch {
            if let previous {
                previous.write(dir)
            } else {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("library-sync.json"))
            }
            if previous?.state != .pending { tracking.settled(dir) }
            throw error
        }
        publishing.insert(dir.path)
        return true
    }

    func finishPublication(_ dir: URL) {
        publishing.remove(dir.path)
        enqueue(dir)
    }

    /// Retry uploads left outstanding by an earlier run. `entries` are the
    /// meetings the caller knows it started; nothing else is looked at.
    func resumePending(_ entries: [URL]) {
        for dir in entries where Receipt.read(dir)?.outstanding != true {
            tracking.settled(dir)
        }
        guard config().destination != nil else { return }
        for dir in entries where FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("transcript.json").path
        ) {
            enqueue(dir)
        }
    }

    func enqueue(_ dir: URL, revision: UUID? = nil) {
        guard !publishing.contains(dir.path), let receipt = Receipt.read(dir), receipt.outstanding,
              revision == nil || revision == receipt.revision, !queue.contains(dir) else { return }
        retries.removeValue(forKey: dir)?.cancel()
        queue.append(dir)
        guard !draining else { return }
        draining = true
        Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            guard CaptureMarker.state(in: dir) == .clear, var receipt = Receipt.read(dir), receipt.outstanding,
                  case .enabled(let baseURL, let token) = config() else { continue }
            let request: URLRequest
            do {
                let metadata = try Metadata.read(dir)
                guard metadata.mayUpload,
                      let meeting = metadata.library, meeting.destination == baseURL,
                      !publishing.contains(dir.path) else { continue }
                if receipt.state == .synced, let title = receipt.title {
                    let resolved = tracking.title(dir, metadata.started) ?? title
                    await sendRename(Self.title(resolved), of: meeting, token: token, in: dir, receipt: receipt)
                    continue
                }
                let transcript = try Transcript.read(dir)
                guard transcript.recordingRevision == metadata.recordingRevision else { continue }
                let title = tracking.title(dir, metadata.started) ?? meeting.title
                guard let prepared = try Self.request(dir, metadata, meeting, token, transcript, title: title) else {
                    receipt.state = .empty
                    receipt.failure = nil
                    receipt.write(dir)
                    tracking.settled(dir)
                    continue
                }
                request = prepared
            } catch {
                failed(dir, receipt, "can't read meeting files")
                continue
            }

            let status = try? await send(request)
            guard Receipt.read(dir)?.revision == receipt.revision else { continue }
            let outcome = Outcome(status: status)
            if outcome == .done {
                receipt.state = .synced
                receipt.failure = nil
                receipt.write(dir)
                attempts[dir] = nil
                tracking.settled(dir)
                rearmStopped()
            } else {
                failed(dir, receipt, status.map { "HTTP \($0)" } ?? "network error", retry: outcome == .retry)
            }
        }
        draining = false
    }

    /// Send a pending rename. A server without the endpoint answers 404: the
    /// rename is dropped rather than replaced by a full upload.
    private func sendRename(_ title: String, of meeting: LibraryMeeting, token: String, in dir: URL, receipt: Receipt) async {
        guard let request = try? Self.rename(meeting, token, title) else { return }
        let status = try? await send(request)
        guard var current = Receipt.read(dir), current.revision == receipt.revision, current.state == .synced else { return }
        guard current.title == receipt.title else {
            // Renamed again while this one was in flight.
            if !queue.contains(dir) { queue.append(dir) }
            return
        }
        let outcome = Outcome(status: status)
        if outcome == .retry {
            failed(dir, current, status.map { "HTTP \($0)" } ?? "network error")
            return
        }
        // Sent, or refused for good (404 is a server without the endpoint):
        // either way the rename is finished with. The meeting itself stays
        // uploaded and the title in the app is unaffected.
        if outcome == .stop {
            FileHandle.standardError.write(Data("library: rename not accepted (\(status.map { "HTTP \($0)" } ?? "no response")); dropped\n".utf8))
        }
        current.title = nil
        current.failure = nil
        current.write(dir)
        attempts[dir] = nil
        tracking.settled(dir)
        if outcome == .done { rearmStopped() }
    }

    private func rearmStopped() {
        let waiting = stopped
        stopped = []
        for dir in waiting.sorted(by: { $0.path < $1.path }) where !queue.contains(dir) {
            if Receipt.read(dir)?.outstanding == true { queue.append(dir) }
        }
    }

    /// One line, at most 500 UTF-16 units (the server's limit), never cut
    /// inside a character.
    static func title(_ raw: String) -> String {
        var title = ""
        var units = 0
        for character in raw.trimmingCharacters(in: .whitespacesAndNewlines) {
            units += character.utf16.count
            guard units <= 500 else { break }
            title.append(character)
        }
        return title
    }

    private func failed(_ dir: URL, _ receipt: Receipt, _ reason: String, retry: Bool = true) {
        var pending = receipt
        pending.failure = reason
        pending.write(dir)
        guard retry else {
            attempts[dir] = nil
            stopped.insert(dir)
            FileHandle.standardError.write(Data("library: \(reason); not retrying until Quilla restarts or settings change\n".utf8))
            return
        }
        let attempt = attempts[dir, default: 0]
        attempts[dir] = attempt + 1
        let delay = Self.delay(base: retryDelay, attempt: attempt)
        FileHandle.standardError.write(Data("library: \(reason); retrying in \(delay.components.seconds)s\n".utf8))
        retries[dir] = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.enqueue(dir, revision: receipt.revision)
        }
    }

    private static func rename(_ meeting: LibraryMeeting, _ token: String, _ title: String) throws -> URLRequest {
        let url = meeting.destination.appendingPathComponent("api/meetings/\(meeting.id.uuidString.lowercased())")
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["title": title])
        return request
    }

    private static func request(
        _ dir: URL, _ metadata: Metadata, _ meeting: LibraryMeeting, _ token: String, _ transcript: Transcript,
        title: String
    ) throws -> URLRequest? {
        let file = dir.appendingPathComponent("transcript.json")
        guard transcript.segments.contains(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return nil }

        let summary = dir.appendingPathComponent("summary.md")
        var markdown: String?
        if let revision = transcript.recordingRevision {
            markdown = Transcript.currentSummary(in: dir, revision: revision)
        } else if let modified = try? summary.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  let written = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified >= (transcript.originalWrite ?? written) {
            markdown = Transcript.currentSummary(in: dir, revision: nil)
        }
        let (duration, overflow) = max(0, metadata.duration_seconds).multipliedReportingOverflow(by: 1000)
        guard !overflow else { throw CocoaError(.fileReadCorruptFile) }
        let body: [String: Any] = [
            "title": Self.title(title),
            "startedAt": ISO8601DateFormatter().string(from: metadata.started),
            "durationMs": duration,
            "source": "mac",
            "transcript": transcript.summaryText,
            "summary": markdown ?? NSNull() as Any,
        ]
        let url = meeting.destination.appendingPathComponent("api/meetings/\(meeting.id.uuidString.lowercased())")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
}
