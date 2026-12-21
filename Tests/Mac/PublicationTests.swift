import AVFoundation
import Foundation
import Testing
@testable import quill

private actor Batch: TranscriptionEngine {
    nonisolated let name = "xai"
    nonisolated let model = "synthetic"
    var calls = [String]()
    let failures: Set<String>
    let silent: Bool

    init(failing failures: Set<String> = [], silent: Bool = false) {
        self.failures = failures
        self.silent = silent
    }

    func prepare() {}
    func release() {}
    func transcribe(_ audio: URL, diarize: Bool) throws -> [TranscriptSegment] {
        let file = audio.lastPathComponent.hasPrefix("quill-gap-") ? "gap" : audio.lastPathComponent
        calls.append(file)
        if failures.contains(file) { throw URLError(.timedOut) }
        return silent ? [] : [.init(start: 0, end: 0.3, text: file, voice: diarize ? "voice" : nil)]
    }
}

private actor Server {
    var requests = [URLRequest]()
    func send(_ request: URLRequest) async throws -> Int { requests.append(request); return 200 }
}

private struct Meeting {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let dir: URL
    let server = Server()
    let library: LibrarySync
    let config = LibraryConfig.enabled(baseURL: URL(string: "https://library.invalid/")!, token: "synthetic")
    var notes: URL { root.appendingPathComponent("notes") }
    var mirror: URL { notes.appendingPathComponent("quill-summary-\(dir.lastPathComponent).md") }

    init(meet: Bool = false, policy: TranscriptionPolicy = .xai) throws {
        let config = self.config
        library = LibrarySync(config: { config }, send: server.send)
        let session = try RecordingSession(root: root, meet: meet, policy: policy, summary: .xai, sync: config)
        dir = session.dir
        try #require(session.stop(destination: config.destination))
        try audio("mic.caf")
        try audio("system.caf")
    }

    func audio(_ file: String) throws {
        try Data(file.utf8).write(to: dir.appendingPathComponent(file))
    }

    func resume(sync: Bool = true) throws {
        let session = try RecordingSession(resumeInto: dir, policy: .xai, summary: .xai, sync: config)
        try audio("mic.r1.caf")
        try audio("system.r1.caf")
        try #require(session.stop(destination: sync ? config.destination : nil))
    }

    func worker(summary: String? = "First note") -> TranscriptionCoordinator {
        TranscriptionCoordinator(library: library, notesDir: { notes }, summaryDestination: { .xai }) { _, _, _ in
            guard let summary else { throw URLError(.timedOut) }
            return .init(text: summary, provider: "mock", model: "mock")
        }
    }

    func uploads() async throws -> [URLRequest] {
        for _ in 0..<200 where library.isSending { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!library.isSending)
        return await server.requests
    }

    func originals() throws -> [Data] {
        try ["transcript.md", "transcript.json", "summary.md", "summary.json", "library-sync.json",
             "mic.caf", "system.caf"].map { try Data(contentsOf: dir.appendingPathComponent($0)) }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test func resumedFailurePreservesPublicationAndRetriesOnlyMissingWork() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    let worker = meeting.worker()
    let first = try await worker.transcribe(dir, policy: .xai, using: Batch())
    try #require(first)
    let initial = try #require(try await meeting.uploads().first)
    let originals = try meeting.originals()
    try "My edited note".write(to: meeting.mirror, atomically: true, encoding: .utf8)
    try meeting.resume()
    let failed = Batch(failing: ["system.r1.caf"])
    await #expect(throws: TranscriptionCoordinator.Incomplete.tracks) {
        try await worker.transcribe(dir, policy: .xai, using: failed)
    }
    #expect(await failed.calls == ["mic.r1.caf", "system.r1.caf"])
    #expect(try meeting.originals() == originals)
    #expect(await LocalMeeting.document(dir).previousRevision)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai) == [dir])
    for policy in [TranscriptionPolicy.recordOnly, .parakeet] {
        #expect(TranscriptionCoordinator.pending([dir], policy: policy).isEmpty)
    }
    await meeting.library.prepare(dir)
    await meeting.library.resumePending([dir])
    #expect(try await meeting.uploads().count == 1)
    let retry = Batch()
    let restarted = meeting.worker(summary: "Combined")
    let success = try await restarted.transcribe(dir, policy: .xai, using: retry)
    #expect(success)
    #expect(await retry.calls == ["system.r1.caf"])
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.partial.json").path))
    let current = await LocalMeeting.document(dir)
    #expect(!current.previousRevision && current.summary == "Combined")
    #expect(try String(contentsOf: meeting.mirror, encoding: .utf8) == "My edited note")
    let requests = try await meeting.uploads()
    try #require(requests.count == 2)
    #expect(requests[1].url == initial.url)
    let body = try #require(try JSONSerialization.jsonObject(with: requests[1].httpBody!) as? [String: Any])
    #expect(body["summary"] as? String == "Combined")
    #expect(body["transcript"] as? String == current.transcript?.summaryText)
    #expect(current.transcript?.segments.map(\.text).sorted() == ["mic.caf", "mic.r1.caf", "system.caf", "system.r1.caf"])
}

@Test func twoFailuresMissingAudioAndSilenceAreDistinct() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    let worker = meeting.worker()
    await #expect(throws: TranscriptionCoordinator.Incomplete.tracks) {
        try await worker.transcribe(dir, policy: .xai, using: Batch(failing: ["mic.caf", "system.caf"]))
    }
    try FileManager.default.removeItem(at: dir.appendingPathComponent("system.caf"))
    await #expect(throws: TranscriptionCoordinator.Incomplete.tracks) {
        try await worker.transcribe(dir, policy: .xai, using: Batch(silent: true))
    }
    #expect(await LocalMeeting.document(dir).transcript == nil)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai) == [dir])
    try meeting.audio("system.caf")
    let success = try await worker.transcribe(dir, policy: .xai, using: Batch(silent: true))
    #expect(success)
    #expect(await LocalMeeting.document(dir).transcript?.segments.isEmpty == true)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
    #expect(try await meeting.uploads().isEmpty)
    #expect(try XAISttEngine.segments(Data(#"{"text":"","words":[]}"#.utf8), diarize: false).isEmpty)
    #expect(throws: XAISttEngine.EngineError.self) {
        try XAISttEngine.segments(Data("{}".utf8), diarize: false)
    }
}

@Test func unfinishedStreamAndFailedGapCannotPublishLockedWordsAlone() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32000))
    buffer.frameLength = 32000
    buffer.floatChannelData?[0].initialize(repeating: 0, count: 32000)
    let audio = try AVAudioFile(forWriting: dir.appendingPathComponent("system.caf"), settings: format.settings)
    try audio.write(from: buffer)
    audio.close()
    let words = [TimedWord(text: "locked", start: 0, end: 0.4)]
    let log = [
        StreamRecord(track: "mic.caf", base: 0, words: words),
        StreamRecord(track: "system.caf", base: 0, words: words),
        StreamRecord(track: "system.caf", gap: [0.5, 1.5]),
        StreamRecord(track: "system.caf", finished: true)
    ]
    let lines = try log.map { try JSONEncoder().encode($0) }
    try Data(lines.joined(separator: [10])).write(to: dir.appendingPathComponent("transcript.streaming.jsonl"))
    let failed = Batch(failing: ["gap"])
    await #expect(throws: TranscriptionCoordinator.Incomplete.tracks) {
        try await meeting.worker().transcribe(dir, policy: .xai, using: failed)
    }
    #expect(await failed.calls == ["mic.caf", "gap"])
    #expect(try await meeting.uploads().isEmpty)
    #expect(await LocalMeeting.document(dir).transcript == nil)
    let retry = Batch()
    _ = try await meeting.worker().transcribe(dir, policy: .xai, using: retry)
    #expect(await retry.calls == ["gap"])
    #expect(try Transcript.read(dir).segments.map(\.text).sorted() == ["gap", "locked", "mic.caf"])
    #expect(try await meeting.uploads().count == 1)
}

@Test func speakerSaveWhileSummarizingPublishesBothTogether() async throws {
    let meeting = try Meeting(meet: true)
    defer { meeting.remove() }
    let dir = meeting.dir
    let worker = TranscriptionCoordinator(library: meeting.library, notesDir: { nil }, summaryDestination: { .xai }) { _, _, _ in
        var edits = MeetSpeakers(try Transcript.read(dir))
        edits.names[1] = "Jo"
        try await meeting.library.saveMeetSpeakers(edits, in: dir)
        #expect(try await meeting.uploads().isEmpty)
        return .init(text: "Final summary", provider: "mock", model: "mock")
    }
    _ = try await worker.transcribe(dir, policy: .xai, using: Batch())
    let requests = try await meeting.uploads()
    try #require(requests.count == 1)
    let body = try #require(try JSONSerialization.jsonObject(with: requests[0].httpBody!) as? [String: Any])
    #expect((body["transcript"] as? String)?.contains("Jo: system.caf") == true)
    #expect(body["summary"] as? String == "Final summary")
}

@Test func failedSummaryNeverReusesOldNotesAndSyncOptOutSticks() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    _ = try await meeting.worker().transcribe(meeting.dir, policy: .xai, using: Batch())
    #expect(try await meeting.uploads().count == 1)
    try meeting.resume(sync: false)
    _ = try await meeting.worker(summary: nil).transcribe(meeting.dir, policy: .xai, using: Batch())
    let doc = await LocalMeeting.document(meeting.dir)
    #expect(doc.summary.isEmpty && doc.transcript?.segments.count == 4)
    #expect(try String(contentsOf: meeting.mirror, encoding: .utf8) == "First note")
    for ext in ["md", "json"] {
        #expect(!FileManager.default.fileExists(atPath: meeting.dir.appendingPathComponent("summary.\(ext)").path))
        #expect(FileManager.default.fileExists(atPath: meeting.dir.appendingPathComponent("summary.previous.\(ext)").path))
    }
    await meeting.library.resumePending([meeting.dir])
    #expect(try await meeting.uploads().count == 1)
}

@Test func recordOnlyNeverReachesBatchOrPublication() async throws {
    let meeting = try Meeting(policy: .recordOnly)
    defer { meeting.remove() }
    let batch = Batch()
    let published = try await meeting.worker().transcribe(meeting.dir, policy: .xai, using: batch)
    #expect(!published)
    #expect(await batch.calls.isEmpty)
    #expect(try await meeting.uploads().isEmpty)
    #expect(TranscriptionCoordinator.pending([meeting.dir], policy: .xai).isEmpty)
}

@Test func legacySingleTrackFailureStaysWithOriginalEngine() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    try Data(#"{"files":{"mic":"mic.caf"}}"#.utf8).write(to: dir.appendingPathComponent("meta.json"))
    try FileManager.default.removeItem(at: dir.appendingPathComponent("system.caf"))
    await #expect(throws: TranscriptionCoordinator.Incomplete.tracks) {
        try await meeting.worker().transcribe(dir, policy: .xai, using: Batch(failing: ["mic.caf"]))
    }
    #expect(TranscriptionCoordinator.pending([dir], policy: .parakeet).isEmpty)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai) == [dir])
    _ = try await meeting.worker().transcribe(dir, policy: .xai, using: Batch())
    #expect(try Transcript.read(dir).segments.map(\.text) == ["mic.caf"])
}

@Test func unreadableMetadataAtResumedStopDoesNotReplacePriorMeeting() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    _ = try await meeting.worker().transcribe(dir, policy: .xai, using: Batch())
    #expect(try await meeting.uploads().count == 1)
    let originals = try meeting.originals()
    let resumed = try RecordingSession(resumeInto: dir, policy: .xai, summary: .xai, sync: meeting.config)
    let meta = dir.appendingPathComponent("meta.json")
    try FileManager.default.moveItem(at: meta, to: dir.appendingPathComponent("saved.json"))
    #expect(!resumed.stop(destination: meeting.config.destination))
    #expect(!FileManager.default.fileExists(atPath: meta.path))
    #expect(try meeting.originals() == originals)
    #expect(TranscriptionCoordinator.pending([dir], policy: .xai).isEmpty)
}

@Test func staleSummaryIsNotPublishedWithNewRecordingRevision() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    _ = try await meeting.worker().transcribe(dir, policy: .xai, using: Batch())
    #expect(try await meeting.uploads().count == 1)
    try meeting.resume()
    _ = try await meeting.worker(summary: "New note").transcribe(dir, policy: .xai, using: Batch())
    #expect(try await meeting.uploads().count == 2)
    #expect(try String(contentsOf: meeting.mirror, encoding: .utf8) == "New note")
    for ext in ["json", "md"] {
        try Data(contentsOf: dir.appendingPathComponent("summary.previous.\(ext)"))
            .write(to: dir.appendingPathComponent("summary.\(ext)"), options: .atomic)
    }
    #expect(await LocalMeeting.document(dir).summary.isEmpty)
    await meeting.library.prepare(dir)
    await meeting.library.enqueue(dir)
    let requests = try await meeting.uploads()
    try #require(requests.count == 3)
    let body = try #require(try JSONSerialization.jsonObject(with: requests[2].httpBody!) as? [String: Any])
    #expect(body["summary"] is NSNull)
}
