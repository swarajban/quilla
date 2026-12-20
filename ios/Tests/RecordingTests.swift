import Foundation
import Testing
@testable import QuillaCore

private func event(_ json: String) -> Event {
    try! JSONDecoder().decode(Event.self, from: Data(json.utf8))
}

private let created = event("""
    {"type":"session.created","session":{"type":"transcription","audio":{"input":{
    "format":{"type":"audio/pcm","rate":24000},"turn_detection":{"type":"server_vad"},
    "transcription":{"model":"gpt-transcribe"}}}}}
    """)
private let start = event(#"{"type":"input_audio_buffer.speech_started","item_id":"a","audio_start_ms":1000}"#)
private let delta = event(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"Hi"}"#)
private let final = event(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"Hello."}"#)

@Test func turnOrderAndFinalReplacement() throws {
    var transcript = Transcript(offset: 60000)
    try transcript.apply(event(#"{"type":"input_audio_buffer.committed","previous_item_id":"a","item_id":"b"}"#))
    try transcript.apply(event(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"b","transcript":"Second."}"#))
    try transcript.apply(start)
    try transcript.apply(delta)
    #expect(transcript.pending)
    #expect(transcript.text == "[00:01:01] Hi\nSecond.")
    try transcript.apply(final)
    try transcript.apply(delta)
    #expect(!transcript.pending)
    #expect(transcript.text == "[00:01:01] Hello.\nSecond.")
    #expect(throws: TranscriptionError.stream) {
        try transcript.apply(event(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"c"}"#))
    }
    #expect(transcript.text == "[00:01:01] Hello.\nSecond.")
}

@Test @MainActor func wireFormat() throws {
    try created.validateSession()
    #expect(throws: TranscriptionError.configuration) {
        try event(#"{"type":"session.created","session":{"type":"realtime"}}"#).validateSession()
    }
    let frame = Data([0, 0, 1, 2])
    let json = try OpenAIStream.message(frame)
    let payload = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
    #expect(payload == ["type": "input_audio_buffer.append", "audio": frame.base64EncodedString()])
}

@MainActor private final class MockMic: Microphone {
    var permission = true
    var continuation: AsyncStream<Data>.Continuation?
    var failure: (@MainActor @Sendable (Error) -> Void)?

    func authorize() async throws {
        if !permission { throw MicError.denied }
    }

    func start(onFailure: @escaping @MainActor @Sendable (Error) -> Void) -> AsyncStream<Data> {
        failure = onFailure
        return AsyncStream { continuation = $0 }
    }

    func stop() {
        continuation?.finish()
        continuation = nil
    }
}

@MainActor private final class MockStream: RealtimeStream {
    let channel = AsyncStream<Event>.makeStream()
    var closed = false
    var sent = [Data]()
    init() { channel.continuation.yield(created) }
    func receive() async throws -> Event {
        for await event in channel.stream { return event }
        throw TranscriptionError.stream
    }
    func append(_ pcm: Data) async throws { sent.append(pcm) }
    func ping() async throws {}
    func close() {
        closed = true
        channel.continuation.finish()
    }
}

@MainActor private func until(_ condition: () -> Bool) async throws {
    let end = ContinuousClock.now.advanced(by: .seconds(4))
    while !condition() {
        guard ContinuousClock.now < end else { throw TranscriptionError.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test @MainActor func stopDrainsAudioAndFinalTextBeforeReview() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let stream = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    recorder.start { stream }
    try await until { recorder.phase == .live }
    let frame = Data(repeating: 1, count: 48_000)
    mic.continuation?.yield(frame)
    stream.channel.continuation.yield(start)
    stream.channel.continuation.yield(delta)
    try await until { recorder.meeting.transcript.hasSuffix("Hi") }
    recorder.stop()
    #expect(mic.continuation == nil)
    #expect(recorder.phase == .finishing)
    stream.channel.continuation.yield(final)
    try await until { recorder.phase == .idle }
    #expect(stream.sent == [frame, Data(count: 96_000)])
    #expect(stream.closed)
    #expect(recorder.meeting.durationMs == 1000)
    #expect(recorder.meeting.transcript == "[00:00:01] Hello.")
    #expect(recorder.notice == nil)
    #expect(try store.load() == [recorder.meeting])
}

@Test @MainActor func interruptionAndConnectionLossKeepTextAndIdentity() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    let id = recorder.meeting.id
    mic.permission = false
    recorder.start { Issue.record("Must not connect without mic permission"); return MockStream() }
    try await until { recorder.phase == .idle }
    #expect(recorder.notice?.contains("Microphone") == true)
    mic.permission = true
    for step in 1...2 {
        let stream = MockStream()
        recorder.start { stream }
        try await until { recorder.phase == .live }
        stream.channel.continuation.yield(delta)
        try await until { recorder.meeting.transcript.split(separator: "\n").count == step }
        if step == 1 { mic.failure?(MicError.interrupted) }
        else { stream.channel.continuation.finish() }
        try await until { recorder.phase == .idle }
        #expect(recorder.notice?.contains(step == 1 ? "Recording" : "Transcription") == true)
        #expect(recorder.meeting.interrupted)
        #expect(recorder.meeting.id == id)
        #expect(try store.load() == [recorder.meeting])
        #expect(stream.closed)
        #expect(mic.continuation == nil)
    }
    #expect(recorder.meeting.transcript == "Hi\nHi")
}

@Test @MainActor func missingProviderNeverStartsAudio() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    recorder.start { throw LibraryError.status(503) }
    try await until { recorder.phase == .idle }
    #expect(mic.failure == nil)
    #expect(recorder.notice?.contains("Transcription") == true)
    #expect(try store.load().isEmpty)
}

@Test @MainActor func sessionRotationKeepsQueuedAudioAndOffsets() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let second = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, rotateAfterMs: 2000)
    recorder.start { first.closed ? second : first }
    try await until { recorder.phase == .live }
    first.channel.continuation.yield(start)
    first.channel.continuation.yield(final)
    mic.continuation?.yield(Data(count: 96000))
    let queued = Data(repeating: 7, count: 48000)
    mic.continuation?.yield(queued)
    try await until { !second.sent.isEmpty }
    #expect(second.sent == [queued])
    second.channel.continuation.yield(start)
    second.channel.continuation.yield(final)
    try await until { recorder.meeting.transcript.contains("[00:00:03]") }
    recorder.stop()
    try await until { recorder.phase == .idle }
    #expect(recorder.meeting.transcript == "[00:00:01] Hello.\n[00:00:03] Hello.")
    #expect(recorder.meeting.durationMs == 3000)
    #expect(try store.load() == [recorder.meeting])
}
