import AVFoundation
import Foundation
import Testing
@testable import quill

private actor Batch: TranscriptionEngine {
    nonisolated let name = "xai"
    nonisolated let model = "synthetic"
    var calls = [String]()
    var repairedFrames: Int64?
    var firstSample: Float?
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
        if file == "gap" {
            let source = try AVAudioFile(forReading: audio)
            repairedFrames = source.length
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 1))
            try source.read(into: buffer, frameCount: 1)
            firstSample = buffer.floatChannelData?[0][0]
        }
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
        TranscriptionCoordinator(library: library, notesDir: { notes }, summaryDestination: { .xai }) { _ in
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

private struct RecoveryBatch: TranscriptionEngine {
    let name = "xai"
    let model = "synthetic"
    let unreadable: Set<String>
    func prepare() async throws {}
    func release() async {}
    func transcribe(_ audio: URL, diarize: Bool) async throws -> [TranscriptSegment] {
        if unreadable.contains(audio.lastPathComponent) { throw XAISttEngine.EngineError.unreadableAudio(audio, nil) }
        return [.init(start: 0, end: 1, text: audio.lastPathComponent)]
    }
}

@Test func recoveredTrackFailureDoesNotHideTheOtherSideOrPublishAnEmptyResult() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tracks: Set<String> = ["mic.caf", "system.caf"]
    for file in tracks { try Data(file.utf8).write(to: dir.appendingPathComponent(file)) }
    try MeetingRecovery.rebuild(dir, liveTranscript: false) { $0.lastPathComponent == "mic.caf" ? 0 : 30 }
    let worker = TranscriptionCoordinator(notesDir: { nil }, summaryDestination: { .disabled })
    try MeetingPolicy.grant(.init(dir: dir, kind: .audio, provider: "xai"))
    await #expect(throws: TranscriptionCoordinator.Incomplete.self) {
        _ = try await worker.transcribe(dir, policy: .xai, explicit: true, using: RecoveryBatch(unreadable: tracks))
    }
    let oneSide = RecoveryBatch(unreadable: ["mic.caf"])
    await #expect(throws: TranscriptionCoordinator.Incomplete.self) {
        _ = try await worker.transcribe(dir, policy: .xai, using: oneSide)
    }
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path))
    let old = dir.appendingPathComponent("transcript.md")
    try Data("Original".utf8).write(to: old)
    await #expect(throws: CocoaError.self) {
        _ = try await worker.transcribe(dir, policy: .xai, explicit: true, using: oneSide)
    }
    #expect(try Data(contentsOf: old) == Data("Original".utf8))
    try FileManager.default.removeItem(at: old)
    let written = try await worker.transcribe(dir, policy: .xai, explicit: true, using: oneSide)
    let transcript = try Transcript.read(dir)
    #expect(written && transcript.segments.map(\.text) == ["system.caf"])
    #expect(transcript.completedFiles == ["system.caf"] && transcript.unreadableTracks == ["mic.caf"])
    let text = try String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8)
    #expect(text.contains("Incomplete transcript: missing audio from the microphone."))
    for file in tracks { #expect(try Data(contentsOf: dir.appendingPathComponent(file)) == Data(file.utf8)) }
}

@Test func recoveredAudioWithOneSavedWordStillGetsAFullExplicitTranscription() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("synthetic".utf8).write(to: dir.appendingPathComponent("mic.caf"))
    let stream = Data(#"{"track":"mic.caf","base":0,"words":[{"text":"First","start":0,"end":1}]}"#.utf8)
    let url = dir.appendingPathComponent("transcript.streaming.jsonl")
    try stream.write(to: url)
    try MeetingRecovery.rebuild(dir, liveTranscript: false) { _ in 3600 }
    guard case .untranscribed(.consent(let ask)) = MeetingWork.state(of: dir, policy: .xai) else {
        Issue.record("A recovered meeting should require explicit consent")
        return
    }
    let worker = TranscriptionCoordinator(notesDir: { nil }, summaryDestination: { .disabled })
    let batch = Batch()
    let refused = try await worker.transcribe(dir, policy: .xai, using: batch)
    #expect(!refused && WorkLedger.entry(for: dir) == nil)
    try MeetingPolicy.grant(ask)
    let written = try await worker.transcribe(dir, policy: .xai, using: batch)
    let calls = await batch.calls
    #expect(written && calls == ["mic.caf"])
    #expect(try Transcript.read(dir).segments.map(\.text) == ["mic.caf"])
    #expect(try Data(contentsOf: url) == stream)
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
    do {
        _ = try await meeting.worker().transcribe(dir, policy: .xai, using: retry)
    } catch {
        let log = try String(contentsOf: dir.appendingPathComponent("transcribe.log"), encoding: .utf8)
        Issue.record("\(log)")
        throw error
    }
    #expect(await retry.calls == ["gap"])
    #expect(try Transcript.read(dir).segments.map(\.text).sorted() == ["gap", "locked", "mic.caf"])
    #expect(try await meeting.uploads().count == 1)
}

@Test func reconnectStartsAfterTheLastLockedWordOfThisTrack() async throws {
    var timeline = StreamTimeline()
    var words = LockedWords(diarize: false)
    #expect(timeline.opened(at: 0, first: true) == nil)
    let before = try JSONDecoder().decode([XAIWord].self, from: Data(#"[{"text":"before","start":29,"end":30}]"#.utf8))
    let locked = words.take(before)
    timeline.dropped(at: 38, locked: words)
    timeline.dropped(at: 40, locked: LockedWords(diarize: false))
    let reconnect = timeline.opened(at: 42, first: false)
    let gap = try #require(reconnect)
    #expect(gap == 30..<42)
    var next = LockedWords(diarize: false)
    let after = try JSONDecoder().decode([XAIWord].self, from: Data(#"[{"text":"after","start":0,"end":1}]"#.utf8))
    let resumed = next.take(after)
    timeline.dropped(at: 47, locked: next)
    #expect(timeline.opened(at: 49, first: false) == 43..<49)
    timeline.dropped(at: 50, locked: LockedWords(diarize: false))
    #expect(timeline.opened(at: 52, first: false) == 49..<52)

    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    _ = try await meeting.worker().transcribe(dir, policy: .xai, using: Batch())
    #expect(try await meeting.uploads().count == 1)
    try meeting.resume()
    let track = "system.r1.caf"
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
    buffer.frameLength = 16000
    let audio = try AVAudioFile(forWriting: dir.appendingPathComponent(track), settings: format.settings)
    for second in 0..<44 {
        buffer.floatChannelData?[0].initialize(repeating: Float(second) / 100, count: 16000)
        try audio.write(from: buffer)
    }
    audio.close()
    let records = [
        StreamRecord(track: track, base: 0, words: locked),
        StreamRecord(track: track, gap: [gap.lowerBound, gap.upperBound]),
        StreamRecord(track: track, base: 42, words: resumed),
        StreamRecord(track: track, finished: true)
    ]
    let lines = try records.map { try JSONEncoder().encode($0) }
    try Data(lines.joined(separator: [10])).write(to: dir.appendingPathComponent("transcript.streaming.jsonl"))
    let engine = Batch()
    let worker = meeting.worker()
    let blocked = try await worker.transcribe(dir, policy: .parakeet, using: engine)
    #expect(!blocked)
    #expect(await engine.calls.isEmpty)
    _ = try await worker.transcribe(dir, policy: .xai, using: engine)
    #expect(await engine.calls == ["mic.r1.caf", "gap"])
    #expect(await engine.repairedFrames == 12 * 16000)
    #expect(await engine.firstSample == 0.30)
    let transcript = try Transcript.read(dir)
    #expect(transcript.segments.suffix(3).map(\.text) == ["before", "gap", "after"])
    #expect(try await meeting.uploads().count == 2)
}

@Test func speakerSaveWhileSummarizingPublishesBothTogether() async throws {
    let meeting = try Meeting(meet: true)
    defer { meeting.remove() }
    let dir = meeting.dir
    let worker = TranscriptionCoordinator(library: meeting.library, notesDir: { nil }, summaryDestination: { .xai }) { _ in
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
    // A meeting with no recorded engine reaches one only after the person
    // confirmed that engine for it.
    let unconfirmed = Batch()
    #expect(try await !meeting.worker().transcribe(dir, policy: .xai, using: unconfirmed))
    #expect(await unconfirmed.calls.isEmpty)
    try MeetingPolicy.grant(.init(dir: dir, kind: .audio, provider: "xai"))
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

@Test func silentTrackThatStreamedToItsEndIsNotUploadedAgain() async throws {
    let meeting = try Meeting()
    defer { meeting.remove() }
    let dir = meeting.dir
    let words = [TimedWord(text: "Only", start: 0, end: 0.3), TimedWord(text: "me.", start: 0.4, end: 0.7)]
    let log = [
        StreamRecord(track: "mic.caf", base: 0, words: words),
        StreamRecord(track: "mic.caf", finished: true),
        StreamRecord(track: "system.caf", finished: true)
    ]
    let lines = try log.map { try JSONEncoder().encode($0) }
    try Data(lines.joined(separator: [10])).write(to: dir.appendingPathComponent("transcript.streaming.jsonl"))
    let engine = Batch()
    let published = try await meeting.worker().transcribe(dir, policy: .xai, using: engine)
    #expect(published)
    #expect(await engine.calls.isEmpty)
    #expect(try Transcript.read(dir).segments.map(\.text) == ["Only me."])

    // A stream that never reached its end still falls back to the whole track.
    let other = try Meeting()
    defer { other.remove() }
    try Data(lines[0]).write(to: other.dir.appendingPathComponent("transcript.streaming.jsonl"))
    let fallback = Batch()
    _ = try await other.worker().transcribe(other.dir, policy: .xai, using: fallback)
    #expect(await fallback.calls == ["mic.caf", "system.caf"])
}
