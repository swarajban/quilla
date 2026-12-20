import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import QuillaCore

private func event(_ json: String) -> Event {
    try! JSONDecoder().decode(Event.self, from: Data(json.utf8))
}

private let created = event(#"{"type":"transcript.created","id":"synthetic-session"}"#)
private let delta = event(#"{"type":"transcript.partial","start":1,"text":"Hi","is_final":false,"speech_final":false}"#)
private let final = event(#"{"type":"transcript.partial","start":1,"text":"Hello.","is_final":true,"speech_final":true}"#)
private let done = event(#"{"type":"transcript.done","duration":2,"text":"","words":[]}"#)

@Test func turnOrderAndFinalReplacement() throws {
    var transcript = Transcript(offset: 60000)
    try transcript.apply(delta)
    #expect(transcript.text == "[00:01:01] Hi")
    try transcript.apply(event(#"{"type":"transcript.partial","start":1,"text":"Hel","is_final":false,"speech_final":false}"#))
    #expect(transcript.text == "[00:01:01] Hel")
    try transcript.apply(final)
    try transcript.apply(delta)
    try transcript.apply(event(#"{"type":"transcript.partial","start":2,"text":"Second.","is_final":true,"speech_final":true}"#))
    #expect(!transcript.done)
    #expect(transcript.text == "[00:01:01] Hello.\n[00:01:02] Second.")
    #expect(throws: TranscriptionError.stream) {
        try transcript.apply(event(#"{"type":"error","message":"private failure"}"#))
    }
    try transcript.apply(event(#"{"type":"transcript.done","duration":3,"text":"Hello. Second.","words":[]}"#))
    #expect(transcript.done)
    #expect(transcript.text == "[00:01:01] Hello.\n[00:01:02] Second.")
}

@Test func stitchedUtteranceAndFullTranscriptDoNotRepeatChunks() throws {
    var transcript = Transcript(offset: 0)
    try transcript.apply(event(#"{"type":"transcript.partial","start":0,"text":"First","is_final":true,"speech_final":false}"#))
    try transcript.apply(delta)
    #expect(transcript.text == "[00:00:00] First Hi")
    try transcript.apply(event(#"{"type":"transcript.partial","start":0,"text":"First sentence.","is_final":true,"speech_final":true}"#))
    #expect(transcript.text == "[00:00:00] First sentence.")
    try transcript.apply(event(#"{"type":"transcript.done","text":"First sentence. Last words.","duration":4}"#))
    #expect(transcript.text == "[00:00:00] First sentence. Last words.")
}

@Test func finalRevisionKeepsEarlierTimesAndReplacesInterim() throws {
    var transcript = Transcript(offset: 3_600_000)
    try transcript.apply(final)
    try transcript.apply(event(#"{"type":"transcript.partial","start":5,"text":"Bye","is_final":false,"speech_final":false}"#))
    try transcript.apply(event(#"{"type":"transcript.done","duration":6,"text":"Hello. Bye!","words":[]}"#))
    #expect(transcript.text == "[01:00:01] Hello.\n[01:00:05] Bye!")
}

@Test func chunkFinalWithoutUtteranceBoundaryIsNotLost() throws {
    var transcript = Transcript(offset: 0)
    try transcript.apply(event(#"{"type":"transcript.partial","start":0,"text":"First","is_final":true,"speech_final":false}"#))
    try transcript.apply(event(#"{"type":"transcript.partial","start":3,"text":"words","is_final":true,"speech_final":false}"#))
    try transcript.apply(done)
    #expect(transcript.text == "[00:00:00] First words")
}

@Test @MainActor func wireFormat() throws {
    try created.validateSession()
    #expect(throws: TranscriptionError.configuration) {
        try event(#"{"type":"session.created","session":{"type":"realtime"}}"#).validateSession()
    }
    #expect(throws: TranscriptionError.configuration) {
        try event(#"{"type":"transcript.created"}"#).validateSession()
    }
    var transcript = Transcript(offset: 0)
    #expect(throws: TranscriptionError.stream) {
        try transcript.apply(event(#"{"type":"transcript.partial","text":"bad","start":1e50}"#))
    }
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
    var endCount = 0
    var autoComplete = true
    init(ready: Bool = true) { if ready { channel.continuation.yield(created) } }
    func receive() async throws -> Event {
        for await event in channel.stream { return event }
        throw TranscriptionError.stream
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        switch message {
        case .data(let bytes):
            #expect(endCount == 0)
            sent.append(bytes)
        case .string(let text):
            #expect(text == #"{"type":"audio.done"}"#)
            endCount += 1
            if autoComplete { channel.continuation.yield(done) }
        @unknown default: Issue.record("Unexpected frame type")
        }
    }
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
    stream.autoComplete = false
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    recorder.start { stream }
    try await until { recorder.phase == .live }
    let frame = Data(repeating: 1, count: 48_000)
    mic.continuation?.yield(frame)
    stream.channel.continuation.yield(delta)
    try await until { recorder.meeting.transcript.hasSuffix("Hi") }
    recorder.stop()
    #expect(mic.continuation == nil)
    #expect(recorder.phase == .finishing)
    try await until { stream.endCount == 1 }
    stream.channel.continuation.yield(final)
    try await until { recorder.meeting.transcript.hasSuffix("Hello.") }
    #expect(recorder.phase == .finishing)
    stream.channel.continuation.yield(done)
    try await until { recorder.phase == .idle }
    #expect(stream.sent == [frame])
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
    #expect(recorder.meeting.transcript == "[00:00:01] Hi\n[00:00:01] Hi")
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

@Test @MainActor func cancelAndRejectedHandshakeNeverStartMicOrExposeProviderErrors() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    for cancel in [true, false] {
        let socket = MockStream(ready: false)
        var opened = false
        recorder.start { opened = true; return socket }
        try await until { opened }
        if cancel {
            recorder.stop()
        } else {
            socket.channel.continuation.yield(event(#"{"type":"error","message":"xai-synthetic"}"#))
        }
        try await until { recorder.phase == .idle && socket.closed }
        #expect((recorder.notice == nil) == cancel)
        #expect(recorder.notice?.contains("xai-synthetic") != true)
        #expect(mic.failure == nil && socket.sent.isEmpty)
        #expect(try store.load().isEmpty)
    }
}

@Test @MainActor func streamFailureWhileDrainingKeepsDraft() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let stream = MockStream()
    stream.autoComplete = false
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    recorder.start { stream }
    try await until { recorder.phase == .live }
    stream.channel.continuation.yield(delta)
    try await until { recorder.meeting.hasText }
    recorder.stop()
    try await until { stream.endCount == 1 }
    stream.channel.continuation.yield(event(#"{"type":"error","message":"xai-synthetic"}"#))
    try await until { recorder.phase == .idle }
    #expect(recorder.meeting.interrupted)
    #expect(recorder.notice?.contains("xai-synthetic") == false)
    #expect(try store.load().first?.transcript == "[00:00:01] Hi")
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
    first.channel.continuation.yield(final)
    mic.continuation?.yield(Data(count: 96000))
    let queued = Data(repeating: 7, count: 48000)
    mic.continuation?.yield(queued)
    try await until { !second.sent.isEmpty }
    #expect(second.sent == [queued])
    second.channel.continuation.yield(final)
    try await until { recorder.meeting.transcript.contains("[00:00:03]") }
    recorder.stop()
    try await until { recorder.phase == .idle }
    #expect(recorder.meeting.transcript == "[00:00:01] Hello.\n[00:00:03] Hello.")
    #expect(recorder.meeting.durationMs == 3000)
    #expect(first.endCount == 1 && second.endCount == 1)
    #expect(try store.load() == [recorder.meeting])
}
