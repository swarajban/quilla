import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private actor MockLibrary {
    var requests: [URLRequest] = []
    var statuses: [Int]
    var blocked: CheckedContinuation<Void, Never>?

    init(_ statuses: [Int]) {
        self.statuses = statuses
    }

    func send(_ request: URLRequest) async throws -> Int {
        requests.append(request)
        let status = statuses.removeFirst()
        if status == -1 { throw URLError(.notConnectedToInternet) }
        if status == 0 {
            await withCheckedContinuation { blocked = $0 }
            return 200
        }
        return status
    }

    func release() {
        blocked?.resume()
        blocked = nil
    }
}

@main
private enum LibrarySyncTests {
    static let base = URL(string: "https://library.example.test/team/")!
    static let config = LibraryConfig(
        ["enabled": true, "base_url": base.absoluteString, "device_token": "ignored"],
        tokenOverride: "synthetic-token"
    )

    static func main() async throws {
        precondition(config.destination == base)
        for invalid in [
            "http://library.example.test", "https://user@library.example.test",
            "https://library.example.test/?secret", "https://library.example.test/#fragment", ""
        ] {
            let settings = LibraryConfig(["enabled": true, "base_url": invalid], tokenOverride: "token")
            precondition(settings.destination == nil)
        }
        for flag: Any in [false, 1, "true"] {
            let settings = LibraryConfig(["enabled": flag, "base_url": base.absoluteString], tokenOverride: "token")
            precondition(settings.destination == nil)
        }
        for token in ["", "bad\ntoken", " ", "extra words"] {
            let settings = LibraryConfig(["enabled": true, "base_url": base.absoluteString], tokenOverride: token)
            precondition(settings.destination == nil)
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("synthetic-private-folder")
        let history = root.appendingPathComponent("before-opt-in")
        let meeting = LibraryMeeting(id: UUID(), destination: base, title: "Planning")
        try writeMeta(in: history, meeting: nil)
        try writeTranscript(in: history, text: "not eligible")
        try writeMeta(in: dir, meeting: meeting)

        let mock = MockLibrary([-1, 503, 204, 401, 201, 0, 299])
        let worker = LibrarySync(config: { config }, retryDelay: .milliseconds(30), send: mock.send)
        await worker.prepare(history)
        precondition(!fm.fileExists(atPath: history.appendingPathComponent("library-sync.json").path))
        await worker.resumePending([history])
        await worker.prepare(dir)
        try writeTranscript(in: dir, text: "hello\nworld")
        await worker.enqueue(dir)
        try await wait { state(dir) == "synced" }
        let attempts = await mock.requests
        precondition(attempts.count == 3)
        for request in attempts {
            precondition(request.httpMethod == "PUT")
            precondition(request.url?.absoluteString == "\(base)api/meetings/\(meeting.id.uuidString.lowercased())")
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
            precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let body = try payload(request)
            precondition(Set(body.keys) == ["title", "startedAt", "durationMs", "source", "transcript", "summary"])
            precondition(body["title"] as? String == "Planning")
            precondition(body["startedAt"] as? String == "2026-01-01T01:00:00Z")
            precondition(body["durationMs"] as? Int == 42_000)
            precondition(body["source"] as? String == "mac")
            precondition(body["transcript"] as? String == "[0:01] me: hello\nworld\n[1:01:01] them: yes")
            precondition(body["summary"] is NSNull)
        }
        precondition(LibrarySync.status(in: root, destination: base) == "library: 1 synced, 0 pending")

        let resumed = LibraryMeeting.resuming(in: dir, config: config)
        precondition(resumed?.id == meeting.id)
        precondition(LibraryMeeting.resuming(in: history, config: config) == nil)
        try writeMeta(in: dir, meeting: resumed, duration: 3900)
        let offline = LibrarySync(config: { config }, send: mock.send)
        await offline.resumePending([dir, history])
        await offline.prepare(dir)
        try writeTranscript(in: dir, text: "updated")
        let summary = dir.appendingPathComponent("summary.md")
        try "## Plan\n- Updated".write(to: summary, atomically: true, encoding: .utf8)
        await offline.enqueue(dir)
        try await wait { receipt(dir)?["failure"] == "HTTP 401" }
        precondition(LibrarySync.status(in: root, destination: base).contains("1 failed"))

        let changed = LibraryConfig.enabled(baseURL: URL(string: "https://other.example.test")!, token: "other")
        precondition(LibraryMeeting.resuming(in: dir, config: changed) == nil)
        for settings in [LibraryConfig.disabled, changed] {
            let paused = LibrarySync(config: { settings }) { _ in fatalError("unexpected upload") }
            await paused.resumePending([history, dir])
        }
        let restarted = LibrarySync(config: { config }, send: mock.send)
        await restarted.resumePending([history, dir])
        try await wait { state(dir) == "synced" }
        let requests = await mock.requests
        precondition(requests.count == 5 && requests.allSatisfy { $0.url == attempts[0].url })
        let updated = try payload(requests[4])
        precondition(updated["summary"] as? String == "## Plan\n- Updated")
        precondition(updated["durationMs"] as? Int == 3_900_000)

        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: summary.path)
        await restarted.prepare(dir)
        try writeTranscript(in: dir, text: "old revision")
        await restarted.enqueue(dir)
        try await wait { await mock.blocked != nil }
        await restarted.prepare(dir)
        try writeTranscript(in: dir, text: "latest revision")
        await restarted.enqueue(dir)
        await mock.release()
        try await wait { state(dir) == "synced" }
        let all = await mock.requests
        precondition(all.count == 7 && all.last?.url == attempts[0].url)
        let latest = try payload(all[6])
        precondition((latest["transcript"] as? String)?.contains("latest revision") == true)
        precondition(latest["summary"] is NSNull)

        let empty = root.appendingPathComponent("silence")
        try writeMeta(in: empty, meeting: LibraryMeeting(id: UUID(), destination: base, title: "Silent"))
        await restarted.prepare(empty)
        try Transcript(engine: "test", model: "test", created_at: "test", segments: []).write(to: empty)
        await restarted.enqueue(empty)
        try await wait { state(empty) == "empty" }
        let count = await mock.requests.count
        precondition(count == 7)
        print("Library sync checks passed")
    }

    static func writeMeta(in dir: URL, meeting: LibraryMeeting?, duration: Int = 42) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var meta: [String: Any] = [
            "started": "2026-01-01T01:00:00Z", "duration_seconds": duration,
            "files": ["mic": "mic.caf", "system": "system.caf"],
        ]
        meta["library"] = meeting?.metadata
        try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
    }

    static func writeTranscript(in dir: URL, text: String) throws {
        try Transcript(engine: "test", model: "test", created_at: "test", segments: [
            .init(speaker: "me", start_ms: 1100, end_ms: 2500, text: text),
            .init(speaker: "them", start_ms: 3661000, end_ms: 3662000, text: "yes"),
        ]).write(to: dir)
    }

    static func receipt(_ dir: URL) -> [String: String]? {
        try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("library-sync.json")))
    }

    static func state(_ dir: URL) -> String? { receipt(dir)?["state"] }

    static func payload(_ request: URLRequest) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    }

    static func wait(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("sync did not settle")
    }
}
