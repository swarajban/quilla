import Foundation
import Testing
@testable import quill

private struct CaptureFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let config = LibraryConfig.enabled(baseURL: URL(string: "https://library.invalid/")!, token: "synthetic")

    func session(_ policy: TranscriptionPolicy = .xai) throws -> RecordingSession {
        try RecordingSession(root: root, name: "Studio call", policy: policy, summary: .disabled, sync: config)
    }

    func resume(_ dir: URL) throws -> RecordingSession {
        try RecordingSession(resumeInto: dir, policy: .xai, summary: .disabled, sync: config)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor UnusedEngine: TranscriptionEngine {
    let name = "xai"
    let model = "mock"
    func prepare() { Issue.record("Unexpected engine preparation") }
    func release() {}
    func transcribe(_ audio: URL, diarize: Bool) throws -> [TranscriptSegment] {
        Issue.record("Interrupted meeting sent for transcription")
        return []
    }
}

@Test func interruptedBeforeFirstStopIsVisibleOnlyLocally() async throws {
    let fixture = CaptureFixture()
    defer { fixture.remove() }
    let dir = try fixture.session(.recordOnly).dir
    let audio = dir.appendingPathComponent("system.caf")
    try Data("partial".utf8).write(to: audio)
    let row = try #require(try await LocalMeeting.scan(fixture.root).first)
    #expect(row.interrupted && row.id == dir && row.title == "Studio call")
    #expect(row.recoveryFiles == [audio])
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("meta.json").path))
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
    let worker = TranscriptionCoordinator()
    #expect(try await !worker.transcribe(dir, policy: .xai, using: UnusedEngine()))
    #expect(try Data(contentsOf: audio) == Data("partial".utf8))
}

@Test func interruptedResumePreservesFirstPublicationAndSkipsPendingSync() async throws {
    let fixture = CaptureFixture()
    defer { fixture.remove() }
    let original = try fixture.session()
    let dir = original.dir
    let sync = LibrarySync(config: { fixture.config }) { _ in
        Issue.record("Unexpected upload")
        return 200
    }
    try #require(original.stop(destination: fixture.config.destination))
    let meta = try SessionMeta.read(from: dir)
    let transcript = Transcript(engine: "xai", model: "mock", created_at: "",
                                segments: [.init(speaker: "me", start_ms: 0, end_ms: 200, text: "First leg")],
                                recordingRevision: meta.revision)
    try transcript.write(to: dir)
    await sync.prepare(dir)
    for name in ["mic.caf", "system.caf", "summary.md", "summary.json"] {
        try Data(name.utf8).write(to: dir.appendingPathComponent(name))
    }
    func snapshot() throws -> [Data] {
        try ["meta.json", "transcript.json", "transcript.md", "summary.json", "summary.md",
             "mic.caf", "system.caf", "library-sync.json"].map { try Data(contentsOf: dir.appendingPathComponent($0)) }
    }
    let before = try snapshot()
    _ = try fixture.resume(dir)
    let audio = ["mic.r1.caf", "system.r1.caf"].map { dir.appendingPathComponent($0) }
    for url in audio { try Data("next".utf8).write(to: url) }
    let list = try await LocalMeeting.scan(fixture.root)
    let row = try #require(list.first)
    #expect(list.count == 1 && row.id == dir && row.interrupted && row.recoveryFiles == audio)
    #expect(await LocalMeeting.document(dir).transcript == transcript)
    #expect(throws: CocoaError.self) { _ = try fixture.resume(dir) }
    await sync.resumePending([dir])
    for _ in 0..<100 where sync.isSending { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!sync.isSending)
    #expect(try snapshot() == before)
    for url in audio { #expect(try Data(contentsOf: url) == Data("next".utf8)) }
}

@Test func failedCaptureWritesNeverCommitOrRestartEarlierWork() async throws {
    for mic in [true, false] {
        let fixture = CaptureFixture()
        defer { fixture.remove() }
        let original = try fixture.session()
        let dir = original.dir
        try #require(original.stop(destination: nil))
        let before = try SessionMeta.read(from: dir)
        #expect(TranscriptionCoordinator.pending([dir], policy: .xai) == [dir])
        let resumed = try fixture.resume(dir)
        let writes = mic ? resumed.mic.writes : resumed.system.writes
        let audio = dir.appendingPathComponent(mic ? "mic.r1.caf" : "system.r1.caf")
        try writes.write { try Data("prefix".utf8).write(to: audio) }
        #expect(throws: CocoaError.self) { try writes.write { throw CocoaError(.fileWriteOutOfSpace) } }
        #expect(resumed.writeFailed)
        #expect(!resumed.stop(destination: nil))
        #expect(try SessionMeta.read(from: dir).snapshot == before.snapshot)
        #expect(try await LocalMeeting.scan(fixture.root).first?.recoveryFiles == [audio])
        #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
        #expect(try await !TranscriptionCoordinator().transcribe(dir, policy: .xai, using: UnusedEngine()))
        #expect(try Data(contentsOf: audio) == Data("prefix".utf8))
    }
}

@Test func failedMetadataCommitKeepsMarkerAndAudio() async throws {
    let fixture = CaptureFixture()
    defer { fixture.remove() }
    let session = try fixture.session()
    let dir = session.dir
    let audio = dir.appendingPathComponent("mic.caf")
    try Data("prefix".utf8).write(to: audio)
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("meta.json"), withIntermediateDirectories: false)
    #expect(!session.stop(destination: nil))
    let row = try #require(try await LocalMeeting.scan(fixture.root).first)
    #expect(row.interrupted && row.recoveryFiles == [audio])
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
    #expect(try Data(contentsOf: audio) == Data("prefix".utf8))
}

@Test func unwritableResumePreservesPriorMetadata() async throws {
    let fixture = CaptureFixture()
    defer { fixture.remove() }
    let original = try fixture.session()
    let dir = original.dir
    try #require(original.stop(destination: nil))
    let before = try SessionMeta.read(from: dir)
    let resumed = try fixture.resume(dir)
    let audio = dir.appendingPathComponent("mic.r1.caf")
    try Data("next".utf8).write(to: audio)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
    #expect(!resumed.stop(destination: nil))
    #expect(try SessionMeta.read(from: dir).snapshot == before.snapshot)
    #expect(try await LocalMeeting.scan(fixture.root).first?.recoveryFiles == [audio])
    #expect(try Data(contentsOf: audio) == Data("next".utf8))
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
}

@Test func cleanStopWinsOverLeftoverMarkerButNotInvalidInput() async throws {
    let fixture = CaptureFixture()
    defer { fixture.remove() }
    let session = try fixture.session()
    let dir = session.dir
    let marker = CaptureMarker.file(in: dir)
    let data = try Data(contentsOf: marker)
    try #require(session.stop(destination: nil))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    try data.write(to: marker)
    #expect(try await LocalMeeting.scan(fixture.root).first?.interrupted == false)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai) == [dir])
    let resumed = try fixture.resume(dir)
    try #require(resumed.stop(destination: nil))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    #expect(try SessionMeta.read(from: dir).tracks.count == 4)
    try Data("{".utf8).write(to: marker)
    #expect(CaptureMarker.state(in: dir) == .unreadable)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
    #expect(throws: CocoaError.self) { _ = try fixture.resume(dir) }
    #expect(try Data(contentsOf: marker) == Data("{".utf8))
    let other = try fixture.session().dir
    let otherMarker = CaptureMarker.file(in: other)
    try FileManager.default.removeItem(at: otherMarker)
    try FileManager.default.createSymbolicLink(at: otherMarker, withDestinationURL: marker)
    #expect(try await LocalMeeting.scan(fixture.root).map(\.id) == [dir])
}

@MainActor @Test func refreshingDuringStartAndCaptureDoesNotOfferRecovery() async throws {
    let fixture = CaptureFixture()
    defer { fixture.remove() }
    let session = try fixture.session()
    let library = MeetingLibrary(root: fixture.root)
    func reload() async throws {
        library.loading = true
        library.refresh()
        for _ in 0..<200 where library.loading { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!library.loading && !library.unreadable)
    }
    library.startingDir = session.dir
    try await reload()
    #expect(library.results.isEmpty && library.selected == nil)
    library.started(LocalMeeting(id: session.dir, started: session.startedAt, duration: 0, meet: false), stream: nil)
    try await reload()
    #expect(library.isLive && library.results.isEmpty && library.selected?.interrupted == false)
    try #require(session.stop(destination: nil))
    library.stopped(processing: true)
    try await reload()
    #expect(library.selected?.interrupted == false && library.results.count == 1)
}
