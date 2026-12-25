import Foundation
import Synchronization
import Testing
@testable import quill

/// Everything a launch could spend or send, counted.
private final class Probe: Sendable {
    let engines = Mutex(0)
    let audio = Mutex([String]())
    let summaries = Mutex(0)
    let uploads = Mutex([URLRequest]())
    let status = Mutex(200)

    var quiet: Bool {
        engines.withLock { $0 } == 0 && audio.withLock { $0 }.isEmpty && summaries.withLock { $0 } == 0
            && uploads.withLock { $0 }.isEmpty
    }
}

private struct ProbeEngine: TranscriptionEngine {
    let name: String
    let model = "synthetic"
    let probe: Probe

    func prepare() {}
    func release() {}
    func transcribe(_ audio: URL, diarize: Bool) -> [TranscriptSegment] {
        probe.audio.withLock { $0.append(audio.lastPathComponent) }
        return [.init(start: 0, end: 0.3, text: audio.lastPathComponent, voice: nil)]
    }
}

/// A recordings folder holding one meeting from every on-disk layout Quilla
/// and its predecessor have written, plus the strays a real archive collects.
private struct Archive {
    static let destination = URL(string: "https://library.invalid/")!
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var root: URL { base.appendingPathComponent("Recordings", isDirectory: true) }
    var notes: URL { base.appendingPathComponent("Notes", isDirectory: true) }
    var outside: URL { base.appendingPathComponent("Elsewhere", isDirectory: true) }
    let config = LibraryConfig.enabled(baseURL: Archive.destination, token: "synthetic")
    let probe = Probe()

    init() throws {
        for dir in [root, notes, outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    func dir(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: true) }

    @discardableResult
    func folder(_ name: String, in parent: URL? = nil, meta: [String: Any]? = nil,
                audio: [String] = ["mic.caf", "system.caf"], files: [String: String] = [:]) throws -> URL {
        let dir = (parent ?? root).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let meta {
            try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
                .write(to: dir.appendingPathComponent("meta.json"))
        }
        for file in audio { try Data("synthetic audio \(file)".utf8).write(to: dir.appendingPathComponent(file)) }
        for (file, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(file)) }
        return dir
    }

    static func meta(_ extra: [String: Any] = [:], files: [String: Any] = ["mic": "mic.caf", "system": "system.caf"],
                     offsets: [String: Any]? = ["mic": 0, "system": 40]) -> [String: Any] {
        var meta: [String: Any] = ["started": "2026-08-06T14:30:00Z", "ended": "2026-08-06T15:00:00Z",
                                   "duration_seconds": 1800, "files": files]
        meta["start_offset_ms"] = offsets
        return meta.merging(extra) { $1 }
    }

    static func transcript(_ extra: String = "") -> String {
        """
        {"engine":"parakeet","model":"parakeet-tdt-0.6b-v3","created_at":"2026-08-06T15:01:00Z",\(extra)
         "segments":[{"speaker":"me","start_ms":0,"end_ms":900,"text":"Synthetic hello"},
                     {"speaker":"them","start_ms":1200,"end_ms":2100,"text":"Synthetic reply"}]}
        """
    }

    static func library(_ id: UUID = UUID()) -> [String: String] {
        ["id": id.uuidString.lowercased(), "destination": destination.absoluteString, "title": "Synthetic sync"]
    }

    static func summary(_ text: String, _ revision: UUID) throws -> String {
        let doc = ["recordingRevision": revision.uuidString, "summary": text, "provider": "xai", "model": "synthetic"]
        return String(decoding: try JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
    }

    static func receipt(_ state: String) -> String {
        #"{"revision":"\#(UUID().uuidString)","state":"\#(state)"}"#
    }

    /// Returns the folders an enumerating launch used to pick up.
    func populate() throws -> Set<String> {
        let words = #"{"track":"mic.caf","base":0,"words":[{"text":"Synthetic","start":0,"end":0.4}]}"# + "\n"
            + #"{"track":"mic.caf","gap":[4,9]}"# + "\n" + #"{"track":"mic.caf","finished":true}"# + "\n"
        // July 2026: timestamp-only folders, no offsets, transcript only.
        try folder("2026-07-25-1430", meta: Self.meta(offsets: nil),
                   files: ["transcript.json": Self.transcript(), "transcript.md": "# 2026-07-25-1430\n"])
        // August 2026: named 12-hour folders, summary mirrored into the vault.
        try folder("2026-08-06-0230p-team-sync", meta: Self.meta(),
                   files: ["transcript.json": Self.transcript(), "transcript.md": "# team sync\n", "summary.md": "## Summary\nMirrored"])
        try Data("## Summary\nMirrored".utf8).write(to: notes.appendingPathComponent("quill-summary-2026-08-06-0230p-team-sync.md"))
        // 24-hour names; this summary never reached the vault.
        try folder("2026-08-07-1015-design-review", meta: Self.meta(),
                   files: ["transcript.json": Self.transcript(), "transcript.md": "# design review\n", "summary.md": "## Summary\nNever mirrored"])
        // Finished audio that was never transcribed.
        try folder("2026-08-20-0900-untranscribed", meta: Self.meta())
        // Streaming era: resumed legs as arrays, a streaming sidecar.
        try folder("2026-08-27-1100-streamed",
                   meta: Self.meta(files: ["mic": ["mic.caf", "mic.r1.caf"], "system": ["system.caf", "system.r1.caf"]],
                                   offsets: ["mic": [0, 600_000], "system": [30, 600_020]]),
                   audio: ["mic.caf", "system.caf", "mic.r1.caf", "system.r1.caf"],
                   files: ["transcript.json": Self.transcript(), "transcript.md": "# streamed\n",
                           "transcript.streaming.jsonl": words, "transcribe.log": "2026-08-27T11:40:00Z done — 2 segments\n"])
        // A batch that failed half way and pinned its engine in the partial file.
        try folder("2026-08-28-1200-half-transcribed", meta: Self.meta(),
                   files: ["transcript.streaming.jsonl": words,
                           "transcript.partial.json": #"{"engine":"xai","results":{}}"#,
                           "transcribe.log": "2026-08-28T12:40:00Z failed system.caf\n"])
        // December 2026: pinned policies and library identity, upload still pending.
        try folder("2026-12-20-1300-sync-pending",
                   meta: Self.meta(["transcription_policy": "xai", "summary_destination": "xai", "library": Self.library()]),
                   files: ["transcript.json": Self.transcript(), "transcript.md": "# sync\n", "summary.md": "## Summary\nPending upload",
                           "library-sync.json": Self.receipt("pending")])
        try folder("2026-12-20-1400-meet",
                   meta: Self.meta(["transcription_policy": "xai", "summary_destination": "disabled", "google_meet": true]),
                   files: ["transcript.json": Self.transcript(#""meetTrackCount":2,"#), "transcript.md": "# meet\n"])
        // Revisioned recordings made by another install of today's app.
        let published = UUID(), unpublished = UUID(), unsent = UUID()
        try folder("2026-12-21-1500-revisioned",
                   meta: Self.meta(["transcription_policy": "xai", "summary_destination": "xai",
                                    "recordingRevision": published.uuidString, "library": Self.library()]),
                   files: ["transcript.json": Self.transcript(#""recordingRevision":"\#(published.uuidString)","#),
                           "transcript.md": "# revisioned\n", "summary.md": "## Summary\nDone",
                           "summary.json": try Self.summary("## Summary\nDone", published),
                           "library-sync.json": Self.receipt("synced")])
        try folder("2026-12-21-1600-revisioned-untranscribed",
                   meta: Self.meta(["transcription_policy": "xai", "summary_destination": "xai",
                                    "recordingRevision": unpublished.uuidString, "library": Self.library()]),
                   files: ["transcript.streaming.jsonl": words])
        try folder("2026-12-21-1700-revisioned-unsent",
                   meta: Self.meta(["transcription_policy": "xai", "summary_destination": "xai",
                                    "recordingRevision": unsent.uuidString, "library": Self.library()]),
                   files: ["transcript.json": Self.transcript(#""recordingRevision":"\#(unsent.uuidString)","#),
                           "transcript.md": "# unsent\n", "summary.md": "## Summary\nUnsent",
                           "summary.json": try Self.summary("## Summary\nUnsent", unsent),
                           "library-sync.json": Self.receipt("pending")])
        try folder("2026-12-22-1100-record-only",
                   meta: Self.meta(["transcription_policy": "recordOnly", "summary_destination": "disabled",
                                    "recordingRevision": UUID().uuidString]))
        // A capture that never stopped cleanly, and audio with no metadata at all.
        let marker = CaptureMarker(revision: UUID(), started: Date(timeIntervalSince1970: 1_800_000_000), leg: 0, meet: false)
        try folder("2026-12-22-0900-interrupted",
                   files: ["capture.json": String(decoding: try JSONEncoder().encode(marker), as: UTF8.self),
                           "transcript.streaming.jsonl": words])
        try folder("2026-12-22-1000-unlisted", files: ["transcript.streaming.jsonl": words])
        // Things that are not meetings but sit in real folders.
        try folder(".hidden-copy", meta: ["files": ["mic": "mic.caf"]], audio: ["mic.caf"])
        let elsewhere = try folder("linked-meeting", in: outside, meta: Self.meta())
        try FileManager.default.createSymbolicLink(at: dir("2026-08-21-0900-linked"), withDestinationURL: elsewhere)
        try Data("not a meeting".utf8).write(to: root.appendingPathComponent("README.txt"))
        return ["2026-08-20-0900-untranscribed", "2026-08-28-1200-half-transcribed",
                "2026-12-21-1600-revisioned-untranscribed", ".hidden-copy", "2026-08-21-0900-linked"]
    }

    /// Every file and folder under the fixture: bytes and modification time.
    func snapshot() throws -> [String: String] {
        var result = [String: String]()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let all = try #require(FileManager.default.enumerator(at: base, includingPropertiesForKeys: keys))
        for case let url as URL in all {
            let info = try url.resourceValues(forKeys: Set(keys))
            let stamp = info.contentModificationDate?.timeIntervalSince1970 ?? 0
            // Relative to the fixture whichever spelling of the temporary
            // folder the enumerator hands back (/var or /private/var).
            let parts = url.pathComponents
            let cut = parts.lastIndex(of: base.lastPathComponent) ?? -1
            let path = "/" + parts[(cut + 1)...].joined(separator: "/")
            if info.isSymbolicLink == true {
                result[path] = "link \(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))"
            } else if info.isDirectory == true {
                result[path] = "dir \(stamp)"
            } else {
                result[path] = "\(stamp) \(try Data(contentsOf: url).base64EncodedString())"
            }
        }
        return result
    }

    func worker(_ policy: TranscriptionPolicy, notes: URL? = nil, summary: String? = "Generated summary") -> TranscriptionCoordinator {
        let probe = probe, config = config, notes = notes ?? self.notes
        let library = LibrarySync(config: { config }, tracking: .ledger) { request in
            probe.uploads.withLock { $0.append(request) }
            return probe.status.withLock { $0 }
        }
        return TranscriptionCoordinator(
            library: library, notesDir: { notes }, summaryDestination: { .xai },
            engines: .init(policy: { policy }, make: { requested in
                probe.engines.withLock { $0 += 1 }
                return ProbeEngine(name: requested.rawValue, probe: probe)
            }),
            generateSummary: { _, _, _ in
                probe.summaries.withLock { $0 += 1 }
                guard let summary else { throw URLError(.timedOut) }
                return .init(text: summary, provider: "mock", model: "mock")
            })
    }

    func launch(_ worker: TranscriptionCoordinator) async throws {
        await worker.resumePending(root: root)
        try await settle(worker)
    }

    func settle(_ worker: TranscriptionCoordinator) async throws {
        for _ in 0..<500 where worker.isProcessing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!worker.isProcessing)
    }

    /// A meeting recorded by this install whose app quit right after Stop.
    func recorded(_ name: String, policy: TranscriptionPolicy = .xai) throws -> RecordingSession {
        let session = try RecordingSession(root: root, name: name, policy: policy, summary: .xai, sync: config)
        for file in ["mic.caf", "system.caf"] { try Data(file.utf8).write(to: session.dir.appendingPathComponent(file)) }
        try #require(session.stop(destination: config.destination))
        return session
    }
}

@Test func launchNeitherReadsForWorkNorWritesAnArchiveFromAnyEra() async throws {
    let archive = try Archive()
    defer { archive.remove() }
    let enumerated = try archive.populate()
    let before = try archive.snapshot()
    let folders = try FileManager.default.contentsOfDirectory(at: archive.root, includingPropertiesForKeys: nil)

    // The folders are real work by the old rules: an enumerating launch would
    // have sent these to the configured engine.
    #expect(Set(TranscriptionCoordinator.pending(folders, policy: .xai).map(\.lastPathComponent)) == enumerated)

    for policy in [TranscriptionPolicy.xai, .parakeet, .recordOnly] {
        try await archive.launch(archive.worker(policy))
        // What a visible window adds: list every meeting and open each one.
        for meeting in try await LocalMeeting.scan(archive.root) { _ = await LocalMeeting.document(meeting.id) }
        for folder in folders { _ = MeetingWork.state(of: folder, policy: policy) }
    }

    #expect(archive.probe.quiet)
    let after = try archive.snapshot()
    #expect(after == before)
    for path in Set(before.keys).symmetricDifference(after.keys).sorted() { Issue.record("Created or removed \(path)") }
    #expect(!FileManager.default.fileExists(atPath: WorkLedger.file(in: archive.root).path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: archive.notes.path).count == 1)
}

@Test func ledgerFromAnotherInstallAuthorizesNothing() async throws {
    let archive = try Archive()
    defer { archive.remove() }
    _ = try archive.populate()
    let other = UUID().uuidString
    let foreign = """
    {"installs":{"\(other)":[
      {"folder":"2026-12-21-1600-revisioned-untranscribed","steps":["transcript","sync"]},
      {"folder":"2026-12-21-1700-revisioned-unsent","steps":["sync"]},
      {"folder":"2026-08-20-0900-untranscribed","steps":["transcript"]}]}}
    """
    try Data(foreign.utf8).write(to: WorkLedger.file(in: archive.root))
    let before = try archive.snapshot()
    #expect(WorkLedger.entries(in: archive.root).isEmpty)
    try await archive.launch(archive.worker(.xai))
    #expect(archive.probe.quiet)
    #expect(try archive.snapshot() == before)

    // This install's own work is added beside the other install's list and
    // removed again without disturbing it.
    func others() throws -> [WorkLedger.Entry] {
        struct File: Decodable { let installs: [String: [WorkLedger.Entry]] }
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: WorkLedger.file(in: archive.root))).installs[other] ?? []
    }
    let original = try others()
    let session = try archive.recorded("Standup")
    #expect(WorkLedger.entries(in: archive.root).map(\.folder) == [session.dir.lastPathComponent])
    #expect(try others() == original && original.count == 3)
    try await archive.launch(archive.worker(.xai))
    #expect(archive.probe.audio.withLock { $0 } == ["mic.caf", "system.caf"])
    #expect(WorkLedger.entries(in: archive.root).isEmpty)
    #expect(try others() == original)
}

@Test func workThisInstallStartedFinishesAfterRelaunchBesideUntouchedHistory() async throws {
    let archive = try Archive()
    defer { archive.remove() }
    _ = try archive.populate()
    let history = try archive.snapshot()
    let session = try archive.recorded("Standup")
    let quiet = try archive.recorded("Private", policy: .recordOnly)
    let name = session.dir.lastPathComponent
    let revision = try #require(try SessionMeta.read(from: session.dir).revision)
    #expect(WorkLedger.entries(in: archive.root) == [.init(folder: name, revision: revision, steps: [.transcript])])

    try await archive.launch(archive.worker(.parakeet))
    #expect(archive.probe.quiet)
    try await archive.launch(archive.worker(.recordOnly))
    #expect(archive.probe.quiet && WorkLedger.entries(in: archive.root).count == 1)

    try await archive.launch(archive.worker(.xai))
    #expect(archive.probe.audio.withLock { $0 } == ["mic.caf", "system.caf"])
    #expect(archive.probe.engines.withLock { $0 } == 1 && archive.probe.summaries.withLock { $0 } == 1)
    #expect(try Transcript.read(session.dir).recordingRevision == revision)
    let uploads = archive.probe.uploads.withLock { $0 }
    try #require(uploads.count == 1)
    #expect(uploads[0].url?.path.hasPrefix("/api/meetings/") == true)
    let mirror = archive.notes.appendingPathComponent("quill-summary-\(name).md")
    #expect(try String(contentsOf: mirror, encoding: .utf8) == "Generated summary")
    #expect(WorkLedger.entries(in: archive.root).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: WorkLedger.file(in: archive.root).path))

    // Nothing recorded before this install moved, and a second launch is idle.
    var after = try archive.snapshot()
    for key in after.keys where key.contains(name) || key.contains(quiet.dir.lastPathComponent) { after[key] = nil }
    var expected = history
    for path in ["/Recordings", "/Notes"] { expected[path] = after[path] }
    #expect(after == expected)
    try await archive.launch(archive.worker(.xai))
    #expect(archive.probe.audio.withLock { $0 }.count == 2 && archive.probe.uploads.withLock { $0 }.count == 1)
}

@Test func failedMirrorAndFailedUploadRetryOnlyThatStepAfterRelaunch() async throws {
    let archive = try Archive()
    defer { archive.remove() }
    let session = try archive.recorded("Review")
    let name = session.dir.lastPathComponent
    let blocked = archive.base.appendingPathComponent("blocked")
    try Data().write(to: blocked)
    archive.probe.status.withLock { $0 = 503 }
    let first = archive.worker(.xai, notes: blocked.appendingPathComponent("Notes"))
    await first.enqueue(session.dir, policy: .xai)
    try await archive.settle(first)
    #expect(archive.probe.audio.withLock { $0 }.count == 2 && archive.probe.uploads.withLock { $0 }.count == 1)
    #expect(WorkLedger.entry(for: session.dir)?.steps == [.transcript, .sync])

    archive.probe.status.withLock { $0 = 200 }
    try await archive.launch(archive.worker(.xai))
    #expect(archive.probe.audio.withLock { $0 }.count == 2 && archive.probe.summaries.withLock { $0 } == 1)
    #expect(archive.probe.uploads.withLock { $0 }.count == 2)
    #expect(FileManager.default.fileExists(atPath: archive.notes.appendingPathComponent("quill-summary-\(name).md").path))
    #expect(WorkLedger.entries(in: archive.root).isEmpty)
}

@Test func oneLegacyMeetingIsTranscribedOnlyWhenTheUserAsksForIt() async throws {
    let archive = try Archive()
    defer { archive.remove() }
    _ = try archive.populate()
    let asked = archive.dir("2026-08-20-0900-untranscribed")
    func state(_ name: String, _ policy: TranscriptionPolicy = .xai) -> MeetingWork.State {
        MeetingWork.state(of: archive.dir(name), policy: policy)
    }
    // An unpinned meeting needs the person's confirmation for this engine.
    let ask = MeetingPolicy.Ask(dir: asked, kind: .audio, provider: "xai")
    #expect(state("2026-08-20-0900-untranscribed") == .untranscribed(.consent(ask)))
    #expect(ask.message.contains("xAI") && ask.message.contains("audio"))
    #expect(state("2026-08-20-0900-untranscribed", .recordOnly) == .untranscribed(.transcriptionOff))
    #expect(state("2026-08-28-1200-half-transcribed", .parakeet) == .untranscribed(.engine(recorded: .xai)))
    #expect(state("2026-07-25-1430") == .transcribed && state("2026-12-21-1500-revisioned") == .transcribed)
    #expect(state("2026-12-22-1100-record-only") == .recordOnly && state("2026-12-22-0900-interrupted") == .interrupted)
    #expect(state("2026-12-22-1000-unlisted") == .unreadable)
    try FileManager.default.removeItem(at: archive.dir("2026-12-21-1600-revisioned-untranscribed").appendingPathComponent("system.caf"))
    #expect(state("2026-12-21-1600-revisioned-untranscribed") == .untranscribed(.missingAudio))

    let worker = archive.worker(.xai)
    for name in ["2026-07-25-1430", "2026-12-22-1100-record-only", "2026-12-22-0900-interrupted",
                 "2026-12-22-1000-unlisted", "2026-12-21-1600-revisioned-untranscribed"] {
        let refused = state(name)
        await #expect(throws: MeetingWork.Refused(state: refused)) { try await worker.request(.transcribe, for: archive.dir(name)) }
        #expect(MeetingWork.Refused(state: refused).errorDescription?.isEmpty == false)
    }
    let off = archive.worker(.recordOnly)
    await #expect(throws: MeetingWork.Refused.self) { try await off.request(.transcribe, for: asked) }
    #expect(archive.probe.quiet && WorkLedger.entries(in: archive.root).isEmpty)

    var before = try archive.snapshot()
    await #expect(throws: MeetingWork.Refused(state: .untranscribed(.consent(ask)))) {
        try await worker.request(.transcribe, for: asked)
    }
    #expect(archive.probe.quiet)
    #expect(try archive.snapshot() == before)
    // Confirmed for xAI: that engine may have it, another still may not.
    try MeetingPolicy.grant(ask)
    #expect(state("2026-08-20-0900-untranscribed") == .untranscribed(nil))
    #expect(state("2026-08-20-0900-untranscribed", .parakeet)
        == .untranscribed(.consent(.init(dir: asked, kind: .audio, provider: "parakeet"))))
    try await worker.request(.transcribe, for: asked)
    try await archive.settle(worker)
    #expect(archive.probe.audio.withLock { $0 } == ["mic.caf", "system.caf"])
    // No summary recipient and no library identity were recorded for it, so
    // its text goes nowhere.
    #expect(archive.probe.summaries.withLock { $0 } == 0 && archive.probe.uploads.withLock { $0 }.isEmpty)
    #expect(try Transcript.read(asked).segments.map(\.text) == ["mic.caf", "system.caf"])
    #expect(state("2026-08-20-0900-untranscribed") == .transcribed && WorkLedger.entries(in: archive.root).isEmpty)
    var after = try archive.snapshot()
    for key in after.keys where key.contains("2026-08-20-0900-untranscribed") || key == "/Recordings" {
        after[key] = nil
        before[key] = nil
    }
    #expect(after == before)
}

@Test func browseOnlyRefusesEveryEngineEntryPointEvenWithItsOwnWorkPending() async throws {
    let archive = try Archive()
    defer { archive.remove() }
    _ = try archive.populate()
    let session = try archive.recorded("Standup")
    let before = try archive.snapshot()
    try await EngineAccess.$scoped.withValue(true) {
        #expect(EngineAccess.browseOnly)
        let worker = archive.worker(.xai)
        try await archive.launch(worker)
        await worker.enqueue(session.dir, policy: .xai)
        await #expect(throws: EngineAccess.BrowseOnly.self) { try await worker.request(.transcribe, for: session.dir) }
        await #expect(throws: EngineAccess.BrowseOnly.self) {
            try await worker.request(.transcribe, for: archive.dir("2026-08-20-0900-untranscribed"))
        }
        #expect(try await !worker.transcribe(session.dir, policy: .xai, using: ProbeEngine(name: "xai", probe: archive.probe)))
        try await archive.settle(worker)
        #expect(throws: EngineAccess.BrowseOnly.self) {
            _ = try RecordingSession(root: archive.root, name: "New", policy: .xai, summary: .xai, sync: archive.config)
        }
        #expect(throws: EngineAccess.BrowseOnly.self) {
            _ = try RecordingSession(resumeInto: session.dir, policy: .xai, summary: .xai, sync: archive.config)
        }
        #expect(!WorkLedger.begin(.sync, for: session.dir) && !WorkLedger.finish(.transcript, for: session.dir))
        #expect(throws: EngineAccess.BrowseOnly.self) { try MeetingRecovery.rebuild(archive.dir("2026-12-22-1000-unlisted")) }
        #expect(throws: EngineAccess.BrowseOnly.self) {
            try MeetingPolicy.grant(.init(dir: archive.dir("2026-08-20-0900-untranscribed"), kind: .audio, provider: "xai"))
        }
        for meeting in try await LocalMeeting.scan(archive.root) { _ = await LocalMeeting.document(meeting.id) }
    }
    #expect(archive.probe.quiet)
    #expect(try archive.snapshot() == before)
    #expect(!EngineAccess.browseOnly && WorkLedger.entries(in: archive.root).count == 1)
}

@Test func ledgerKeepsOnlyOutstandingStepsAndIgnoresDamage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = WorkLedger.file(in: root)
    let one = root.appendingPathComponent("one"), two = root.appendingPathComponent("two")
    #expect(WorkLedger.finish(.sync, for: one) && !FileManager.default.fileExists(atPath: file.path))
    let first = UUID(), second = UUID()
    #expect(WorkLedger.begin(.transcript, for: one, revision: first))
    #expect(WorkLedger.begin(.sync, for: one) && WorkLedger.begin(.sync, for: two))
    #expect(WorkLedger.entry(for: one) == .init(folder: "one", revision: first, steps: [.transcript, .sync]))
    #expect(WorkLedger.begin(.transcript, for: one, revision: second) && WorkLedger.entry(for: one)?.revision == second)
    #expect(WorkLedger.finish(.transcript, for: one) && WorkLedger.entry(for: one)?.steps == [.sync])
    let saved = try Data(contentsOf: file)
    #expect(WorkLedger.finish(.transcript, for: one))
    #expect(try Data(contentsOf: file) == saved)
    #expect(WorkLedger.finish(.sync, for: one) && WorkLedger.finish(.sync, for: two))
    #expect(!FileManager.default.fileExists(atPath: file.path))

    for damage in ["{", #"{"installs":{"\#(WorkLedger.install.uuidString)":[{"folder":"../escape","steps":["sync"]},{"folder":".hidden","steps":["sync"]},{"folder":"empty","steps":[]}]}}"#] {
        try Data(damage.utf8).write(to: file)
        #expect(WorkLedger.entries(in: root).isEmpty)
        #expect(WorkLedger.finish(.sync, for: one))
        #expect(try Data(contentsOf: file) == Data(damage.utf8))
    }
    try FileManager.default.removeItem(at: file)
    try saved.write(to: root.appendingPathComponent("real.json"))
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("real.json"))
    #expect(WorkLedger.entries(in: root).isEmpty)
}
