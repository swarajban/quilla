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
    let transcription_policy: String?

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
    }

    private struct Receipt: Codable {
        enum State: String, Codable { case pending, synced, empty }
        let revision: UUID
        var state: State
        var failure: String?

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
    private let retryDelay: Duration
    private let tracking: Tracking

    init(
        config: @escaping @Sendable () -> LibraryConfig = Config.library,
        retryDelay: Duration = .seconds(300),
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
        }
        var report = "library: \(synced) synced, \(pending) pending"
        if failed > 0 { report += " (\(failed) failed; see library-sync.json in the recording folder)" }
        return report
    }

    func prepare(_ dir: URL) {
        guard LibraryMeeting.resuming(in: dir, config: config()) != nil else { return }
        queue.removeAll { $0 == dir }
        retries.removeValue(forKey: dir)?.cancel()
        Receipt(revision: UUID(), state: .pending).write(dir)
        tracking.pending(dir)
    }

    func beginPublication(_ transcript: Transcript, in dir: URL, metadata: Data) throws -> Bool {
        guard CaptureMarker.state(in: dir) == .clear,
              try Data(contentsOf: dir.appendingPathComponent("meta.json")) == metadata else { return false }
        let previous = Receipt.read(dir)
        prepare(dir)
        do {
            try transcript.write(to: dir)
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
        for dir in entries where Receipt.read(dir)?.state != .pending {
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
        guard !publishing.contains(dir.path), let receipt = Receipt.read(dir), receipt.state == .pending,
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
            guard CaptureMarker.state(in: dir) == .clear, var receipt = Receipt.read(dir), receipt.state == .pending,
                  case .enabled(let baseURL, let token) = config() else { continue }
            let request: URLRequest
            do {
                let metadata = try Metadata.read(dir)
                guard metadata.transcription_policy != "recordOnly",
                      let meeting = metadata.library, meeting.destination == baseURL,
                      !publishing.contains(dir.path) else { continue }
                let transcript = try Transcript.read(dir)
                guard transcript.recordingRevision == metadata.recordingRevision else { continue }
                guard let prepared = try Self.request(dir, metadata, meeting, token, transcript) else {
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
            if let status, (200..<300).contains(status) {
                receipt.state = .synced
                receipt.failure = nil
                receipt.write(dir)
                tracking.settled(dir)
            } else {
                failed(dir, receipt, status.map { "HTTP \($0)" } ?? "network error")
            }
        }
        draining = false
    }

    private func failed(_ dir: URL, _ receipt: Receipt, _ reason: String) {
        var pending = receipt
        pending.failure = reason
        pending.write(dir)
        FileHandle.standardError.write(Data("library: \(reason); retrying in 5 minutes\n".utf8))
        retries[dir] = Task { [weak self, retryDelay] in
            do { try await Task.sleep(for: retryDelay) } catch { return }
            await self?.enqueue(dir, revision: receipt.revision)
        }
    }

    private static func request(
        _ dir: URL, _ metadata: Metadata, _ meeting: LibraryMeeting, _ token: String, _ transcript: Transcript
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
            "title": meeting.title,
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
