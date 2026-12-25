import Foundation
import AVFoundation
import Testing
@testable import quill

private let words = """
    [{"text":"first","start":0,"end":0.5,"speaker":0},
     {"text":"second","start":0.5,"end":0.9,"speaker":1},
     {"text":"other","start":0.9,"end":1.3,"speaker":"invalid"},
     {"text":"unknown","start":1.3,"end":1.6},
     {"text":"again","start":1.6,"end":2,"speaker":0}]
    """

private struct Fixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let destination = URL(string: "https://example.invalid/")!
    let meetingID = UUID()

    init() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try writeMeta()
    }

    func writeMeta(meet: Bool = true, resumed: Bool = false) throws {
        let files = ["mic": resumed ? ["mic.caf", "mic.r1.caf"] : ["mic.caf"],
                     "system": resumed ? ["system.caf", "system.r1.caf"] : ["system.caf"]]
        for file in files.values.joined() { try Data().write(to: dir.appendingPathComponent(file)) }
        let meta: [String: Any] = [
            "files": files, "start_offset_ms": ["mic": [0, 9000], "system": [100, 9200]],
            "google_meet": meet, "started": "2026-01-01T00:00:00Z", "duration_seconds": 40,
            "library": LibraryMeeting(id: meetingID, destination: destination, title: "Test").metadata
        ]
        try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

private actor Batch: TranscriptionEngine {
    nonisolated let name = "mock"
    nonisolated let model = "test"
    var requests: [String: Bool] = [:]

    func prepare() {}
    func transcribe(_ audio: URL, diarize: Bool) throws -> [TranscriptSegment] {
        requests[audio.lastPathComponent] = diarize
        let segments = try XAISttEngine.segments(Data("{\"words\":\(words)}".utf8), diarize: diarize)
        // The microphone carries the user's own words at those times. A
        // word-for-word copy of the call would be speaker bleed, which the
        // pipeline now leaves out.
        guard audio.lastPathComponent.hasPrefix("mic") else { return segments }
        return segments.enumerated().map {
            TranscriptSegment(start: $1.start, end: $1.end, text: "own words \($0)", voice: $1.voice)
        }
    }
    func release() {}
}

@Test func streamReconnectAndMerge() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let decoded = try JSONDecoder().decode([XAIWord].self, from: Data(words.utf8))
    var stream = LockedWords(diarize: true)
    let first = stream.take(decoded)
    #expect(stream.take(decoded).isEmpty)
    #expect(first[0].voice == first[4].voice)
    #expect(first[2].voice == nil && first[3].voice == nil)
    var reconnected = LockedWords(diarize: true)
    let second = reconnected.take(decoded)
    #expect(first[0].voice != second[0].voice)
    var mic = LockedWords(diarize: false)
    #expect(mic.take(decoded).allSatisfy { $0.voice == nil })
    let log = [
        StreamRecord(track: "system.caf", base: 0, words: first),
        StreamRecord(track: "system.caf", base: 5, words: second)
    ]
    let lines = try log.map { try JSONEncoder().encode($0) }
    try Data(lines.joined(separator: [10])).write(to: fixture.dir.appendingPathComponent("transcript.streaming.jsonl"))
    let batch = Batch()
    let meta = try SessionMeta.read(from: fixture.dir)
    let transcript = try await TranscriptionCoordinator().assemble(fixture.dir, meta: meta, engine: batch)
    #expect(await batch.requests == ["mic.caf": false])
    #expect(transcript.segments.map(\.speaker) == [
        "me", "Speaker 1", "Speaker 2", "Remote", "Speaker 1",
        "Speaker 3", "Speaker 4", "Remote", "Speaker 3"
    ])
    #expect(transcript.segments[3].text == "other unknown")
    #expect(transcript.segments[5].start_ms == 5100)
}

@Test func batchScopesAndResume() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let coordinator = TranscriptionCoordinator()
    let batch = Batch()
    let old = try await coordinator.assemble(fixture.dir, meta: SessionMeta.read(from: fixture.dir), engine: batch)
    #expect(await batch.requests == ["mic.caf": false, "system.caf": true])
    var edits = MeetSpeakers(old)
    edits.names[1] = "Alex"
    try JSONEncoder().encode(edits.edited()).write(to: fixture.dir.appendingPathComponent("transcript.previous.json"))
    try fixture.writeMeta(resumed: true)
    let next = Batch()
    let merged = try await coordinator.assemble(fixture.dir, meta: SessionMeta.read(from: fixture.dir), engine: next)
    #expect(await next.requests == ["mic.r1.caf": false, "system.r1.caf": true])
    #expect(merged.segments.map(\.speaker) == [
        "me", "Alex", "Speaker 2", "Remote", "Alex", "me", "Speaker 3", "Speaker 4", "Remote", "Speaker 3"
    ])
    let a = try XAISttEngine.segments(Data("{\"words\":\(words)}".utf8), diarize: true)
    let b = try XAISttEngine.segments(Data("{\"words\":\(words)}".utf8), diarize: true)
    #expect(a.first?.voice != b.first?.voice)
    let fallback = try XAISttEngine.segments(Data(#"{"text":"no labels"}"#.utf8), diarize: true)
    #expect(fallback.first?.voice == nil && fallback.first?.text == "no labels")
}

@Test func gapUsesFreshVoiceWithoutRenumberingLiveText() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let track = "system.caf"
    let file = fixture.dir.appendingPathComponent(track)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80000))
    buffer.frameLength = 80000
    buffer.floatChannelData?[0].initialize(repeating: 0, count: 80000)
    let audio = try AVAudioFile(forWriting: file, settings: format.settings)
    try audio.write(from: buffer)
    audio.close()
    let log = [
        StreamRecord(track: track, base: 0, words: [.init(text: "Before", start: 0, end: 1, voice: "a:0")]),
        StreamRecord(track: track, gap: [1, 4]),
        StreamRecord(track: track, base: 4, words: [.init(text: "After", start: 0, end: 1, voice: "b:0")])
    ]
    let lines = try log.map { try JSONEncoder().encode($0) }
    try Data(lines.joined(separator: [10])).write(to: fixture.dir.appendingPathComponent("transcript.streaming.jsonl"))
    let batch = Batch()
    let meta = try SessionMeta.read(from: fixture.dir)
    let merged = try await TranscriptionCoordinator().assemble(fixture.dir, meta: meta, engine: batch)
    #expect(merged.segments.map(\.speaker) == [
        "me", "Speaker 1", "Speaker 3", "Speaker 4", "Remote", "Speaker 3", "Speaker 2"
    ])
    #expect(merged.segments.last?.text == "After")
    #expect(merged.segments.last?.start_ms == 4100)
    #expect(await batch.requests.count == 2)
}

@Test func requestsOnlyOptInWhenEnabled() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    for enabled in [false, true] {
        let url = StreamingSttClient.endpoint(sampleRate: 48000, language: "en", terms: ["Word"], diarize: enabled)
        #expect(url.absoluteString.contains("diarize=true") == enabled)
        #expect(url.absoluteString.contains("keyterm=Word"))
        let data = XAISttEngine.multipartBody(
            boundary: "synthetic", language: "en", keyTerms: [],
            fileURL: fixture.dir.appendingPathComponent("system.caf"), diarize: enabled)
        let body = String(decoding: data, as: UTF8.self)
        #expect(body.contains("name=\"diarize\"\r\n\r\ntrue") == enabled)
    }
}

@Test func standaloneStaysTwoTracks() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.writeMeta(meet: false)
    let batch = Batch()
    let meta = try SessionMeta.read(from: fixture.dir)
    let transcript = try await TranscriptionCoordinator().assemble(fixture.dir, meta: meta, engine: batch)
    #expect(await batch.requests == ["mic.caf": false, "system.caf": false])
    #expect(transcript.segments.map(\.speaker) == ["me", "them"])
    #expect(transcript.meetTrackCount == nil)
}

private let sample = Transcript(engine: "mock", model: "test", created_at: "now", segments: [
    .init(speaker: "me", start_ms: 0, end_ms: 3000, text: "Let's check the west warehouse count first."),
    .init(speaker: "Speaker 1", start_ms: 4000, end_ms: 6000, text: "Please bring seven purple lanterns on Friday.", voice: 1),
    .init(speaker: "Speaker 1", start_ms: 7000, end_ms: 9000, text: "Set aside two crates for the museum.", voice: 1),
    .init(speaker: "Remote", start_ms: 11000, end_ms: 13000, text: "Yes."),
    .init(speaker: "Speaker 2", start_ms: 330000, end_ms: 334000, text: "The driver just arrived at our north entrance.", voice: 2)
], meetTrackCount: 2)

private let export = """
    Attendees
    No Show, Jules, Martin
    Transcript
    00:00:00
    Owner: let's check the west warehouse count first
    Jules: Please bring seven purple lanterns on Friday!
    Jules: Set aside two crates for the museum.
    No Show: Yes.
    00:05:00
    Martin: The driver just arrived at our north entrance.
    """

@Test func alignedLocalExportRequiresConfirmation() throws {
    let matches = MeetTranscript.suggestions(export: export, for: sample)
    #expect(matches.count == 2)
    #expect(matches[.voice(1)]?.name == "Jules")
    #expect(matches[.voice(2)]?.name == "Martin")
    #expect(try MeetSpeakers(sample).edited() == sample)
    let conflict = export.replacingOccurrences(of: "Jules: Set", with: "Martin: Set")
    #expect(MeetTranscript.suggestions(export: conflict, for: sample)[.voice(1)] == nil)
    let drift = export.replacingOccurrences(of: "00:05:00", with: "00:55:00")
    #expect(MeetTranscript.suggestions(export: drift, for: sample).isEmpty)
    let duplicate = export + "\nAnother: The driver just arrived at our north entrance."
    #expect(MeetTranscript.suggestions(export: duplicate, for: sample)[.voice(2)] == nil)
    let one = "00:00:00\nGuess: Please bring seven purple lanterns on Friday.\nOther: Yes."
    #expect(MeetTranscript.suggestions(export: one, for: sample).isEmpty)
    #expect(MeetTranscript.suggestions(export: "Attendees: Anyone", for: sample).isEmpty)
    let echo = export.replacingOccurrences(of: "Owner:", with: "Martin:")
    #expect(MeetTranscript.suggestions(export: echo, for: sample)[.voice(2)] == nil)
    let timed = "[00:03:10] Jules: Please bring seven purple lanterns on Friday.\n[00:08:36] Martin: The driver just arrived at our north entrance."
    #expect(MeetTranscript.suggestions(export: timed, for: sample).count == 2)
    #expect(MeetTranscript.suggestions(export: timed.replacingOccurrences(of: "08:36", with: "07:36"), for: sample).isEmpty)
}

private actor Uploads {
    var requests: [URLRequest] = []
    func send(_ request: URLRequest) -> Int { requests.append(request); return 200 }
}

@Test func correctAndClearWithLibrarySync() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let dir = fixture.dir
    try sample.write(to: dir)
    try "Original summary".write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    let uploads = Uploads()
    let library = LibrarySync(config: { .enabled(baseURL: fixture.destination, token: "test") }) {
        await uploads.send($0)
    }
    var edits = MeetSpeakers(sample)
    edits.names[1] = "Jo"
    edits.exceptions[2] = "Lee"
    edits.exceptions[3] = "Renée"
    try await library.saveMeetSpeakers(edits, in: dir)
    let saved = try Transcript.read(dir)
    #expect(saved.segments.map(\.speaker) == ["me", "Jo", "Lee", "Renée", "Speaker 2"])
    let markdown = try String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8)
    #expect(markdown.contains("[0:04] Jo:"))
    for _ in 0..<100 where await uploads.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    let request = try #require(await uploads.requests.first)
    #expect(request.url?.lastPathComponent == fixture.meetingID.uuidString.lowercased())
    let payload = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
    #expect(payload["transcript"] as? String == saved.summaryText)
    #expect(payload["summary"] as? String == "Original summary")
    await #expect(throws: MeetSpeakers.EditError.stale) { try await library.saveMeetSpeakers(edits, in: dir) }
    var corrected = MeetSpeakers(saved)
    corrected.names[1] = "A\nme: injection"
    #expect(throws: MeetSpeakers.EditError.invalidName) { try corrected.edited() }
    corrected.names[1] = ""
    corrected.exceptions[2] = nil
    corrected.exceptions[3] = ""
    try await library.saveMeetSpeakers(corrected, in: dir)
    #expect(try Transcript.read(dir).segments == sample.segments)
}
