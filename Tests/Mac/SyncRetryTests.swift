import Foundation
import Synchronization
import Testing
@testable import quill

private final class Wire: Sendable {
    let requests = Mutex([(at: ContinuousClock.Instant, request: URLRequest)]())
    let statuses = Mutex([Int?]())
    init(_ statuses: [Int?]) { self.statuses.withLock { $0 = statuses } }

    var sent: [URLRequest] { requests.withLock { $0.map(\.request) } }

    func send(_ request: URLRequest) async throws -> Int {
        requests.withLock { $0.append((.now, request)) }
        let next = statuses.withLock { $0.isEmpty ? 204 : $0.removeFirst() }
        guard let next else { throw URLError(.notConnectedToInternet) }
        return next
    }
}

private struct Synced {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let config = LibraryConfig.enabled(baseURL: URL(string: "https://library.invalid/")!, token: "synthetic")

    func remove() { try? FileManager.default.removeItem(at: root) }

    func meeting(_ name: String, sync: Bool = true, policy: TranscriptionPolicy = .xai) throws -> URL {
        let session = try RecordingSession(root: root, name: name, policy: policy, summary: .xai,
                                           sync: sync ? config : .disabled)
        try #require(session.stop(destination: sync ? config.destination : nil))
        let meta = try SessionMeta.read(from: session.dir)
        try Transcript(engine: "xai", model: "mock", created_at: "",
                       segments: [.init(speaker: "me", start_ms: 0, end_ms: 500, text: "Synthetic line")],
                       recordingRevision: meta.revision).write(to: session.dir)
        return session.dir
    }

    func worker(_ wire: Wire, delay: Duration = .milliseconds(20), config: LibraryConfig? = nil) -> LibrarySync {
        let config = config ?? self.config
        return LibrarySync(config: { config }, retryDelay: delay, tracking: .ledger, send: wire.send)
    }

    func idle(_ sync: LibrarySync, for duration: Duration = .milliseconds(300)) async throws {
        try await Task.sleep(for: duration)
        for _ in 0..<300 where sync.isSending { try await Task.sleep(for: .milliseconds(10)) }
    }

    func receipt(_ dir: URL) -> [String: String]? {
        (try? Data(contentsOf: dir.appendingPathComponent("library-sync.json")))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
    }

    func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@Test func aRegeneratedSummaryOnlyResendsTheEnrolledCurrentRevision() async throws {
    let fixture = Synced()
    defer { fixture.remove() }
    let wire = Wire([204])
    let sync = fixture.worker(wire)
    let local = try fixture.meeting("Local", sync: false)
    let enrolled = try fixture.meeting("Enrolled")
    let revision = try SessionMeta.read(from: enrolled).revision
    await sync.summaryChanged(local, revision: try SessionMeta.read(from: local).revision)
    await sync.summaryChanged(enrolled, revision: UUID())
    #expect(fixture.receipt(local) == nil && fixture.receipt(enrolled) == nil)
    try SummaryDocument.write(.init(text: "Updated.", provider: "xai", model: "mock"), to: enrolled, revision: revision)
    await sync.summaryChanged(enrolled, revision: revision)
    try await fixture.idle(sync)
    try #require(wire.sent.count == 1)
    let body = try fixture.body(wire.sent[0])
    #expect((body["summary"] as? String)?.contains("Updated.") == true)
}

@Test func rejectedUploadIsSentOnceAndTransientFailuresBackOff() async throws {
    #expect(LibrarySync.Outcome(status: 204) == .done && LibrarySync.Outcome(status: nil) == .retry)
    for status in [408, 429, 500, 503] { #expect(LibrarySync.Outcome(status: status) == .retry) }
    for status in [400, 401, 403, 404, 413, 301] { #expect(LibrarySync.Outcome(status: status) == .stop) }
    #expect((0..<8).map { LibrarySync.delay(base: .seconds(30), attempt: $0).components.seconds }
        == [30, 60, 120, 240, 480, 960, 1800, 1800])
    #expect(LibrarySync.delay(base: .seconds(3600), attempt: 3) == .seconds(3600))

    let fixture = Synced()
    defer { fixture.remove() }
    let rejected = try fixture.meeting("Rejected")
    let wire = Wire([401])
    let sync = fixture.worker(wire)
    await sync.prepare(rejected)
    await sync.enqueue(rejected)
    try await fixture.idle(sync)
    #expect(wire.sent.count == 1)
    #expect(fixture.receipt(rejected)?["state"] == "pending" && fixture.receipt(rejected)?["failure"] == "HTTP 401")
    // Still listed, so a relaunch or a settings change tries once more.
    #expect(WorkLedger.entry(for: rejected)?.steps.contains(.sync) == true)
    await fixture.worker(Wire([204])).resumePending([rejected])
    try await fixture.idle(sync, for: .milliseconds(50))

    let flaky = try fixture.meeting("Flaky")
    let slow = Wire([nil, 503, 429, 204])
    let retrying = fixture.worker(slow, delay: .milliseconds(40))
    await retrying.prepare(flaky)
    await retrying.enqueue(flaky)
    for _ in 0..<300 where fixture.receipt(flaky)?["state"] != "synced" { try await Task.sleep(for: .milliseconds(10)) }
    let times = slow.requests.withLock { $0.map(\.at) }
    try #require(times.count == 4)
    let gaps = zip(times, times.dropFirst()).map { $1 - $0 }
    #expect(gaps[0] >= .milliseconds(40) && gaps[1] >= .milliseconds(80) && gaps[2] >= .milliseconds(160))
    #expect(fixture.receipt(flaky)?["failure"] == nil && WorkLedger.entry(for: flaky)?.steps.contains(.sync) != true)
}

@Test func calendarTitlesStayLocalForUploadsClearedRenamesAndOldPendingReceipts() async throws {
    let fixture = Synced()
    defer { fixture.remove() }
    let dir = try fixture.meeting("")
    let wire = Wire([204, 204, 204, 204])
    let sync = fixture.worker(wire)
    let privateTitle = "Calendar metadata stays local"
    try Data(#"{"title":"Calendar metadata stays local"}"#.utf8).write(to: dir.appendingPathComponent("context.json"))
    let insights = dir.appendingPathComponent("insights.json")
    try Data(#"{"title":"Generated heading"}"#.utf8).write(to: insights)
    #expect(MeetingTitle.resolve(in: dir, started: Date()).source == .calendar)
    await sync.prepare(dir)
    await sync.enqueue(dir)
    try await fixture.idle(sync, for: .milliseconds(80))
    try MeetingUserData.update(in: dir) { $0.title = "Explicit rename" }
    await sync.rename(dir, to: "Explicit rename")
    try await fixture.idle(sync, for: .milliseconds(80))
    try MeetingUserData.update(in: dir) { $0.title = nil }
    await sync.rename(dir, to: privateTitle)
    try await fixture.idle(sync, for: .milliseconds(80))
    try FileManager.default.removeItem(at: insights)
    var stale = try #require(fixture.receipt(dir))
    stale["title"] = privateTitle
    try JSONEncoder().encode(stale).write(to: dir.appendingPathComponent("library-sync.json"))
    await sync.resumePending([dir])
    try await fixture.idle(sync)
    try #require(wire.sent.count == 4)
    let titles = try wire.sent.map { try fixture.body($0)["title"] as? String }
    #expect(titles.prefix(3) == ["Generated heading", "Explicit rename", "Generated heading"])
    #expect(titles[3]?.hasPrefix("Meeting at ") == true)
    #expect(wire.sent.allSatisfy { !String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains(privateTitle) })
}

@Test func renameSendsOnlyATitleAndOnlyForAMeetingAlreadyInTheLibrary() async throws {
    let fixture = Synced()
    defer { fixture.remove() }
    let synced = try fixture.meeting("Weekly")
    let wire = Wire([204, 204, nil, 204, 404])
    let sync = fixture.worker(wire, delay: .milliseconds(20))
    await sync.prepare(synced)
    await sync.enqueue(synced)
    try await fixture.idle(sync, for: .milliseconds(50))
    #expect(wire.sent.count == 1 && fixture.receipt(synced)?["state"] == "synced")
    let upload = try fixture.body(wire.sent[0])
    #expect(upload["title"] as? String == "weekly")

    await sync.rename(synced, to: "  Q3 budget review \n")
    try await fixture.idle(sync, for: .milliseconds(50))
    try #require(wire.sent.count == 2)
    let patch = wire.sent[1]
    #expect(patch.httpMethod == "PATCH" && patch.url == wire.sent[0].url)
    #expect(patch.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
    let renamed = try fixture.body(patch)
    #expect(renamed.count == 1 && renamed["title"] as? String == "Q3 budget review")
    #expect(fixture.receipt(synced)?["title"] == nil && fixture.receipt(synced)?["state"] == "synced")
    #expect(WorkLedger.entry(for: synced)?.steps.contains(.sync) != true)

    // Offline: the rename waits in the receipt, survives a relaunch and is retried.
    await sync.rename(synced, to: "Budget")
    for _ in 0..<300 where wire.sent.count < 4 { try await Task.sleep(for: .milliseconds(10)) }
    try await fixture.idle(sync, for: .milliseconds(30))
    #expect(wire.sent.count == 4 && wire.sent[3].httpMethod == "PATCH")
    #expect(try fixture.body(wire.sent[3])["title"] as? String == "Budget")
    #expect(fixture.receipt(synced)?["title"] == nil)

    // A server without the endpoint: dropped, never turned into a full upload.
    await sync.rename(synced, to: "Old server")
    try await fixture.idle(sync)
    #expect(wire.sent.count == 5 && wire.sent.allSatisfy { $0.httpMethod == "PATCH" || $0 == wire.sent[0] })
    #expect(fixture.receipt(synced)?["title"] == nil && WorkLedger.entry(for: synced)?.steps.contains(.sync) != true)

    // Never for meetings outside the library, whatever they are renamed to.
    let local = try fixture.meeting("Local only", sync: false)
    let quiet = try fixture.meeting("Record only", policy: .recordOnly)
    let waiting = try fixture.meeting("Not sent yet")
    let silent = Wire([])
    let other = fixture.worker(silent)
    await other.prepare(waiting)
    try MeetingUserData.update(in: waiting) { $0.title = "Renamed before upload" }
    for dir in [local, quiet, waiting] { await other.rename(dir, to: "New name") }
    let elsewhere = fixture.worker(silent, config: .enabled(baseURL: URL(string: "https://other.invalid/")!, token: "other"))
    let off = fixture.worker(silent, config: .disabled)
    await elsewhere.rename(synced, to: "Elsewhere")
    await off.rename(synced, to: "Off")
    try await fixture.idle(other, for: .milliseconds(100))
    #expect(silent.sent.isEmpty)
    #expect(fixture.receipt(local) == nil && fixture.receipt(quiet) == nil && fixture.receipt(synced)?["title"] == nil)

    // The upload that was still waiting carries the title the app shows.
    await other.enqueue(waiting)
    try await fixture.idle(other, for: .milliseconds(50))
    try #require(silent.sent.count == 1 && silent.sent[0].httpMethod == "PUT")
    #expect(try fixture.body(silent.sent[0])["title"] as? String == "Renamed before upload")
}

@Test func longNamesInAnyScriptStillMakeAFolderTheRecordingCanStartIn() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for name in [String(repeating: "会議", count: 60), String(repeating: "Ünïcödé-", count: 40), String(repeating: "a", count: 300),
                 String(repeating: "👩‍👩‍👧‍👦 team ", count: 30)] {
        let slug = RecordingSession.slugify(name)
        #expect(slug.count <= 80 && slug.utf8.count <= 180 && !slug.hasSuffix("-"))
        let session = try RecordingSession(root: root, name: name, policy: .recordOnly, summary: .disabled, sync: .disabled)
        #expect(session.dir.lastPathComponent.utf8.count <= 255)
        #expect(FileManager.default.fileExists(atPath: session.dir.path))
    }
    #expect(RecordingSession.slugify("Team sync: Q3 / budget") == "team-sync-q3-budget")
}

@Test func refusedUploadsGetOneMoreTryAfterTheNextSuccessAndBadPinsNeverUpload() async throws {
    let fixture = Synced()
    defer { fixture.remove() }
    let refused = try fixture.meeting("Refused")
    let later = try fixture.meeting("Later")
    // The token is wrong, then fixed: the meeting the server refused goes up
    // with the next one, without waiting for a relaunch.
    let wire = Wire([401, 204, 204])
    let sync = fixture.worker(wire)
    await sync.prepare(refused)
    await sync.enqueue(refused)
    try await fixture.idle(sync, for: .milliseconds(100))
    #expect(wire.sent.count == 1 && fixture.receipt(refused)?["failure"] == "HTTP 401")
    await sync.prepare(later)
    await sync.enqueue(later)
    for _ in 0..<300 where fixture.receipt(refused)?["state"] != "synced" { try await Task.sleep(for: .milliseconds(10)) }
    #expect(wire.sent.count == 3 && fixture.receipt(later)?["state"] == "synced" && fixture.receipt(refused)?["failure"] == nil)

    // A pin that is present but null, mis-cased or unknown is a refusal, as
    // for every other destination: nothing is uploaded.
    let silent = Wire([])
    let strict = fixture.worker(silent)
    for (index, pin) in ["null", #""XAI""#, #""bogus""#, "7", #""recordOnly""#].enumerated() {
        let dir = try fixture.meeting("Odd pin \(index)")
        let url = dir.appendingPathComponent("meta.json")
        var text = try String(contentsOf: url, encoding: .utf8)
        let range = try #require(text.range(of: #""transcription_policy" : "xai""#))
        text.replaceSubrange(range, with: #""transcription_policy" : \#(pin)"#)
        try text.write(to: url, atomically: true, encoding: .utf8)
        await strict.prepare(dir)
        await strict.enqueue(dir)
        await strict.resumePending([dir])
    }
    try await fixture.idle(strict, for: .milliseconds(100))
    #expect(silent.sent.isEmpty)
}

@Test func titlesFitTheServerLimitAndARefusedRenameIsDropped() async throws {
    // 500 UTF-16 units, never half a character.
    let family = "👩‍👩‍👧‍👦"
    let long = LibrarySync.title(String(repeating: family, count: 200))
    #expect(long.utf16.count <= 500 && long.utf16.count > 480 && long.allSatisfy { String($0) == family })
    #expect(LibrarySync.title(String(repeating: "a", count: 600)).count == 500)
    #expect(LibrarySync.title("  Q3 budget \n") == "Q3 budget" && LibrarySync.title(" \n ").isEmpty)

    let fixture = Synced()
    defer { fixture.remove() }
    let synced = try fixture.meeting("Weekly")
    let wire = Wire([204, 400, 204])
    let sync = fixture.worker(wire)
    await sync.prepare(synced)
    await sync.enqueue(synced)
    try await fixture.idle(sync, for: .milliseconds(50))
    await sync.rename(synced, to: String(repeating: family, count: 200))
    try await fixture.idle(sync, for: .milliseconds(150))
    // Refused: one attempt, then gone from the receipt and from the ledger.
    try #require(wire.sent.count == 2)
    let sentTitle = try #require(try fixture.body(wire.sent[1])["title"] as? String)
    #expect(sentTitle.utf16.count <= 500 && !sentTitle.isEmpty)
    #expect(fixture.receipt(synced)?["title"] == nil && fixture.receipt(synced)?["state"] == "synced")
    #expect(fixture.receipt(synced)?["failure"] == nil && WorkLedger.entry(for: synced)?.steps.contains(.sync) != true)
    // A later rename still works.
    await sync.rename(synced, to: "Budget")
    try await fixture.idle(sync, for: .milliseconds(50))
    try #require(wire.sent.count == 3)
    #expect(try fixture.body(wire.sent[2])["title"] as? String == "Budget")
}
