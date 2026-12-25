import Foundation
import Testing
@testable import quill

private struct Unlisted {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    static let lines = [
        #"{"track":"mic.caf","base":0,"words":[{"text":"Shall","start":1.0,"end":1.2},{"text":"we","start":1.25,"end":1.4},{"text":"start?","start":1.45,"end":1.9}]}"#,
        #"{"track":"system.caf","base":0,"words":[{"text":"Yes,","start":2.6,"end":2.9},{"text":"go","start":2.95,"end":3.1},{"text":"ahead.","start":3.15,"end":3.6}]}"#,
        #"{"track":"system.caf","gap":[40,55.4]}"#,
        #"{"track":"system.caf","base":55.4,"words":[{"text":"Back","start":0.2,"end":0.5},{"text":"again.","start":0.55,"end":1.0}]}"#,
        #"{"track":"mic.caf","finished":true}"#,
    ]

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    func remove() { try? FileManager.default.removeItem(at: root) }

    func folder(_ name: String, audio: [String] = ["mic.caf", "system.caf"], sidecar: String? = nil,
                files: [String: String] = [:]) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for file in audio { try Data("synthetic \(file)".utf8).write(to: dir.appendingPathComponent(file)) }
        if let sidecar { try Data(sidecar.utf8).write(to: dir.appendingPathComponent("transcript.streaming.jsonl")) }
        for (file, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(file)) }
        return dir
    }

    func contents(_ dir: URL) throws -> [String: Data] {
        var result = [String: Data]()
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            result[file] = try Data(contentsOf: dir.appendingPathComponent(file))
        }
        return result
    }
}

@Test func unlistedRecordingIsRebuiltFromItsLiveTranscriptWithoutLeavingTheMac() async throws {
    let fixture = try Unlisted()
    defer { fixture.remove() }
    // The final line is torn, as after a crash mid-append.
    let sidecar = Unlisted.lines.joined(separator: "\n") + "\n" + #"{"track":"mic.caf","base":60,"words":[{"te"#
    let dir = try fixture.folder("2026-08-06-0230p-team-sync", sidecar: sidecar)
    let before = try fixture.contents(dir)
    #expect(try await LocalMeeting.scan(fixture.root).isEmpty)
    // The strict reader keeps everything before the torn tail too.
    #expect(StreamingIndex.read(from: dir)?.values.reduce(0) { $0 + $1.words.count } == 8)

    let found = try #require(MeetingRecovery.candidates(in: fixture.root).first)
    #expect(found.dir == dir && found.audio == ["mic.caf", "system.caf"] && found.liveWords == 8 && !found.interrupted)
    let time = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: found.started)
    #expect(time.year == 2026 && time.month == 8 && time.day == 6 && time.hour == 14 && time.minute == 30)
    #expect(try fixture.contents(dir) == before)

    let outcome = try MeetingRecovery.rebuild(dir) { $0.lastPathComponent == "mic.caf" ? 1802.4 : 1801 }
    #expect(outcome == .init(segments: 3, untranscribedSeconds: 15, wroteTranscript: true))
    let after = try fixture.contents(dir)
    for (file, data) in before { #expect(after[file] == data) }
    #expect(Set(after.keys).subtracting(before.keys) == ["meta.json", "transcript.json", "transcript.md", "transcribe.log"])

    let row = try #require(try await LocalMeeting.scan(fixture.root).first)
    #expect(row.id == dir && !row.interrupted && row.duration == 1802 && row.started == found.started)
    let transcript = try Transcript.read(dir)
    #expect(transcript.segments.map(\.speaker) == ["me", "them", "them"])
    #expect(transcript.segments.map(\.text) == ["Shall we start?", "Yes, go ahead.", "Back again."])
    #expect(transcript.segments.map(\.start_ms) == [1000, 2600, 55600])
    let meta = try SessionMeta.read(from: dir)
    #expect(meta.tracks.map(\.file) == ["mic.caf", "system.caf"] && meta.policy == nil && meta.revision == nil)
    #expect(meta.isPublished(in: dir) && meta.allowedSummary(current: .xai) == nil)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
    #expect(String(decoding: after["transcribe.log"] ?? Data(), as: UTF8.self).contains("about 15s of audio not transcribed"))

    #expect(MeetingRecovery.candidates(in: fixture.root).isEmpty)
    #expect(throws: MeetingRecovery.Failure.alreadyListed) { try MeetingRecovery.rebuild(dir) }
    #expect(try fixture.contents(dir) == after)
}

@Test func rebuildWithoutLiveWordsListsTheMeetingAndLeavesItForAnExplicitTranscription() async throws {
    let fixture = try Unlisted()
    defer { fixture.remove() }
    let bare = try fixture.folder("2026-08-07-1015", audio: ["mic.caf"])
    let declined = try fixture.folder("2026-08-08-0900-declined", sidecar: Unlisted.lines.joined(separator: "\n"))
    let kept = try fixture.folder("2026-08-09-0900-kept", sidecar: Unlisted.lines.joined(separator: "\n"),
                                  files: ["transcript.json": "existing", "transcribe.log": "earlier line\n"])
    #expect(MeetingRecovery.candidates(in: fixture.root).map(\.dir) == [kept, declined, bare])

    let none = Outcome(segments: 0, untranscribedSeconds: 0, wroteTranscript: false)
    #expect(try MeetingRecovery.rebuild(bare) { _ in 61.7 } == none)
    let unreadable = Outcome(segments: 0, untranscribedSeconds: 0, wroteTranscript: false,
                             unreadableTracks: ["mic.caf", "system.caf"])
    #expect(try MeetingRecovery.rebuild(declined, liveTranscript: false) { _ in nil } == unreadable)
    #expect(try MeetingRecovery.rebuild(kept) { _ in nil } == unreadable)
    #expect(try Data(contentsOf: kept.appendingPathComponent("transcript.json")) == Data("existing".utf8))
    #expect(try String(contentsOf: kept.appendingPathComponent("transcribe.log"), encoding: .utf8).hasPrefix("earlier line\n"))
    for dir in [bare, declined] {
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path))
        #expect(TranscriptionCoordinator.pending([dir], policy: .xai) == [dir])
    }
    let rows = try await LocalMeeting.scan(fixture.root)
    #expect(rows.map(\.id) == [kept, declined, bare] && rows.map(\.duration) == [56, 56, 61])
    #expect(try SessionMeta.read(from: bare).tracks.map(\.file) == ["mic.caf"])

    typealias Outcome = MeetingRecovery.Outcome
}

@Test func savedWordsAndAnotherWorkingTrackDoNotMaskAZeroFrameRecording() async throws {
    let fixture = try Unlisted()
    defer { fixture.remove() }
    let dir = try fixture.folder("2026-08-09-0900-recovery", sidecar: Unlisted.lines.joined(separator: "\n"))
    let before = try fixture.contents(dir)
    let outcome = try MeetingRecovery.rebuild(dir, liveTranscript: false) { $0.lastPathComponent == "mic.caf" ? 0 : 30 }
    #expect(outcome.unreadableTracks == ["mic.caf"] && !outcome.wroteTranscript)
    let recovered = try #require(try await LocalMeeting.scan(fixture.root).first)
    #expect(recovered.duration == 56)
    let after = try fixture.contents(dir)
    for (file, data) in before { #expect(after[file] == data) }
}

@Test func interruptedFirstCaptureBecomesAFinishedMeetingAndOtherFoldersAreRefused() async throws {
    let fixture = try Unlisted()
    defer { fixture.remove() }
    // The app died mid-capture: the session object is gone, its marker is not.
    let dir = try RecordingSession(root: fixture.root, name: "Crashed call", meet: true, policy: .xai,
                                   summary: .xai, sync: .disabled).dir
    for file in ["mic.caf", "system.caf"] { try Data("synthetic".utf8).write(to: dir.appendingPathComponent(file)) }
    let voiced = #"{"track":"system.caf","base":0,"words":[{"text":"Hello.","start":0.5,"end":0.9,"voice":"a:0"},{"text":"Hi.","start":1.5,"end":1.8,"voice":"a:1"}]}"#
    try Data(voiced.utf8).write(to: dir.appendingPathComponent("transcript.streaming.jsonl"))
    guard case .interrupted(let marker) = CaptureMarker.state(in: dir) else {
        Issue.record("Expected an interrupted capture")
        return
    }
    let found = try #require(MeetingRecovery.candidate(dir))
    #expect(found.interrupted && found.started == marker.started && found.liveWords == 2)

    let outcome = try MeetingRecovery.rebuild(dir) { _ in 12 }
    #expect(outcome.segments == 2 && outcome.wroteTranscript)
    #expect(CaptureMarker.state(in: dir) == .clear)
    #expect(FileManager.default.fileExists(atPath: CaptureMarker.file(in: dir).path))
    let meta = try SessionMeta.read(from: dir)
    #expect(meta.revision == marker.revision && meta.meet && meta.isPublished(in: dir) && meta.policy == nil)
    let transcript = try Transcript.read(dir)
    #expect(transcript.segments.map(\.speaker) == ["Speaker 1", "Speaker 2"] && transcript.meetTrackCount == 2)
    let row = try #require(try await LocalMeeting.scan(fixture.root).first)
    #expect(!row.interrupted && row.meet && row.duration == 12)

    // A resumed leg that was interrupted keeps its earlier meeting: not ours to rebuild.
    let finished = try RecordingSession(root: fixture.root, name: "Finished", policy: .xai, summary: .xai, sync: .disabled)
    try #require(finished.stop(destination: nil))
    _ = try RecordingSession(resumeInto: finished.dir, policy: .xai, summary: .xai, sync: .disabled)
    try Data("next".utf8).write(to: finished.dir.appendingPathComponent("mic.r1.caf"))
    let other = try fixture.contents(finished.dir)
    #expect(MeetingRecovery.candidate(finished.dir) == nil)
    #expect(throws: MeetingRecovery.Failure.alreadyListed) { try MeetingRecovery.rebuild(finished.dir) }
    #expect(try fixture.contents(finished.dir) == other)

    // Not recordings at all.
    let empty = try fixture.folder("2026-08-10-0900-empty", audio: [])
    let hidden = try fixture.folder(".2026-08-10-1000-hidden")
    let target = try fixture.folder("2026-08-10-1100-target")
    let link = fixture.root.appendingPathComponent("2026-08-10-1200-link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    try Data("{".utf8).write(to: CaptureMarker.file(in: try fixture.folder("2026-08-10-1300-bad-marker")))
    #expect(MeetingRecovery.candidates(in: fixture.root).map(\.dir) == [target])
    for dir in [empty, link, fixture.root.appendingPathComponent("2026-08-10-1300-bad-marker"), fixture.root.appendingPathComponent("missing")] {
        #expect(throws: MeetingRecovery.Failure.notRecoverable) { try MeetingRecovery.rebuild(dir) }
    }
    #expect(MeetingRecovery.candidate(hidden) != nil)
}

@Test func recoveryKeepsCaptureLimitsAndDoesNotQueueTheMeeting() throws {
    let fixture = try Unlisted()
    defer { fixture.remove() }
    for policy in [TranscriptionPolicy.recordOnly, .parakeet, .xai] {
        let dir = try fixture.folder(policy.rawValue)
        var marker = CaptureMarker(revision: UUID(), started: Date(), leg: 0, meet: false)
        try marker.begin(in: dir)
        try marker.pin(.init(audio: policy.rawValue, text: "disabled"), in: dir)
        WorkLedger.begin(.transcript, for: dir, revision: marker.revision)
        try MeetingRecovery.rebuild(dir, liveTranscript: false) { _ in 30 }
        #expect(WorkLedger.entry(for: dir) == nil)
        #expect(try SessionMeta.read(from: dir).policy == policy)
        let other = policy == .xai ? "parakeet" : "xai"
        #expect(!MeetingPolicy.decide(.audio, for: dir, provider: other).isAllowed)
        #expect(!MeetingPolicy.decide(.text, for: dir, provider: "xai", libraryWide: true).isAllowed)
    }
}

@Test func interruptedResumeCanOnlyBecomeASeparateLocalCopyWithTheSameRestrictions() throws {
    let fixture = try Unlisted()
    defer { fixture.remove() }
    let first = try RecordingSession(root: fixture.root, policy: .parakeet, summary: .disabled, sync: .disabled)
    let dir = first.dir
    try Data("old audio".utf8).write(to: dir.appendingPathComponent("mic.caf"))
    try #require(first.stop(destination: nil))
    try Data("old publication".utf8).write(to: dir.appendingPathComponent("transcript.md"))
    _ = try RecordingSession(resumeInto: dir, policy: .parakeet, summary: .disabled, sync: .disabled)
    guard case .interrupted(let marker) = CaptureMarker.state(in: dir) else {
        Issue.record("Expected interrupted continuation")
        return
    }
    let mic = dir.appendingPathComponent(marker.mic)
    let data = Data("resumed audio".utf8)
    try data.write(to: mic)
    #expect(throws: MeetingRecovery.Failure.recent) {
        try MeetingRecovery.copyContinuation(in: dir, marker: marker) { _ in 30 }
    }
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: mic.path)
    let original = try fixture.contents(dir)
    let (copy, unreadable) = try MeetingRecovery.copyContinuation(in: dir, marker: marker) { _ in 30 }
    #expect(copy != dir && unreadable.isEmpty)
    #expect(try fixture.contents(dir) == original)
    #expect(try Data(contentsOf: copy.appendingPathComponent("mic.caf")) == data)
    #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent("transcript.md").path))
    #expect(WorkLedger.entry(for: copy) == nil)
    #expect(MeetingPolicy.decide(.audio, for: copy, provider: "xai") == .refused(.pinned(to: "parakeet")))
    #expect(MeetingPolicy.decide(.text, for: copy, provider: "xai") == .refused(.summariesOff))
    #expect(throws: MeetingRecovery.Failure.alreadyCopied) {
        try MeetingRecovery.copyContinuation(in: dir, marker: marker) { _ in 30 }
    }
}

@Test func recoveredStartTimeComesFromTheFolderNameInEitherScheme() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Chicago")!
    func time(_ name: String) -> DateComponents? {
        let dir = URL(fileURLWithPath: "/nonexistent/\(name)", isDirectory: true)
        let date = MeetingRecovery.started(of: dir, audio: [], calendar: calendar)
        guard date.timeIntervalSince1970 > 0 else { return nil }
        return calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    }
    #expect(time("2026-08-06-1430") == DateComponents(year: 2026, month: 8, day: 6, hour: 14, minute: 30))
    #expect(time("2026-08-06-0230p-team-sync")?.hour == 14 && time("2026-08-06-1230a")?.hour == 0)
    #expect(time("2026-08-06-1215p-2")?.hour == 12 && time("2026-08-06-930a-standup")?.hour == 9)
    for name in ["2026-13-45-0900", "2026-08-06-2530", "2026-08-06-0975", "notes", "2026-08-06"] {
        #expect(time(name) == nil)
    }
}
