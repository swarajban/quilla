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

@Test func finalPunctuationKeepsLaterTurnTimes() throws {
    var transcript = Transcript(offset: 60_000)
    try transcript.apply(event(#"{"type":"transcript.partial","start":0,"text":"Yes.","is_final":true,"speech_final":true}"#))
    try transcript.apply(event(#"{"type":"transcript.partial","start":2,"text":"Next step.","is_final":true,"speech_final":true}"#))
    try transcript.apply(event(#"{"type":"transcript.partial","start":5,"text":"Done.","is_final":true,"speech_final":true}"#))
    try transcript.apply(event(#"{"type":"transcript.done","text":"Yes! Next, step? Done."}"#))
    #expect(transcript.text == "[00:01:00] Yes!\n[00:01:02] Next, step?\n[00:01:05] Done.")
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
    var starts = 0
    var continuation: AsyncStream<Data>.Continuation?
    var failure: (@MainActor @Sendable (Error) -> Void)?

    func authorize() async throws {
        if !permission { throw MicError.denied }
    }

    func start(onFailure: @escaping @MainActor @Sendable (Error) -> Void) -> AsyncStream<Data> {
        starts += 1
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
    var failSend = false
    var holdAt: Int?
    var suspendedSend: CheckedContinuation<Void, Never>?
    var suspendedReceive: CheckedContinuation<Event, Never>?
    var pauseReceive = false
    init(ready: Bool = true) { if ready { channel.continuation.yield(created) } }
    func receive() async throws -> Event {
        if pauseReceive {
            return await withCheckedContinuation { suspendedReceive = $0 }
        }
        for await event in channel.stream { return event }
        throw TranscriptionError.stream
    }
    func ping() async throws {}
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        switch message {
        case .data(let bytes):
            #expect(endCount == 0)
            if sent.count == holdAt {
                await withCheckedContinuation { suspendedSend = $0 }
                try Task.checkCancellation()
            }
            if failSend { throw TranscriptionError.stream }
            sent.append(bytes)
        case .string(let text):
            #expect(text == #"{"type":"audio.done"}"#)
            endCount += 1
            if autoComplete { channel.continuation.yield(done) }
        @unknown default: Issue.record("Unexpected frame type")
        }
    }
    func releaseSend() {
        holdAt = nil
        suspendedSend?.resume()
        suspendedSend = nil
    }
    func close() {
        closed = true
        releaseSend()
        channel.continuation.finish()
    }
}

@MainActor private func until(timeout: Duration = .seconds(4), _ condition: () -> Bool) async throws {
    let end = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        guard ContinuousClock.now < end else { throw TranscriptionError.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test(arguments: [false, true]) @MainActor func lateFinalCannotDiscardFailedSend(timed: Bool) async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let second = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, retryDelay: .zero)
    first.holdAt = 2
    recorder.start { first.closed ? second : first }
    try await until { recorder.phase == .live }
    let frames = (1...3).map { Data(repeating: UInt8($0), count: 4800) }
    for frame in frames { mic.continuation?.yield(frame) }
    try await until { first.suspendedSend != nil }
    first.channel.continuation.yield(Event(type: "transcript.partial", id: nil, text: "One.", start: 0,
                                           duration: timed ? 0.3 : nil, is_final: true, speech_final: true))
    try await until { recorder.meeting.transcript.hasSuffix("One.") }
    first.failSend = true
    first.releaseSend()
    try await until { first.closed && recorder.link == .streaming }
    recorder.stop()
    try await until { recorder.phase == .idle }
    #expect(first.sent == Array(frames.prefix(2)))
    #expect(second.sent == (timed ? [frames[2]] : frames))
    #expect(second.endCount == 1 && mic.starts == 1)
    #expect(try store.load().first?.transcript == "[00:00:00] One.")
}

@Test(arguments: [0, 1]) @MainActor func connectedStopDrainsBriefBacklog(heldFrame: Int) async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let stream = MockStream()
    stream.holdAt = 0
    stream.autoComplete = false
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    recorder.start { stream }
    try await until { recorder.phase == .live }
    let frames = (1...4).map { Data(repeating: UInt8($0), count: 4800) }
    for frame in frames { mic.continuation?.yield(frame) }
    try await until { stream.suspendedSend != nil && recorder.elapsed == 400 }
    if heldFrame == 1 {
        stream.releaseSend()
        stream.holdAt = 1
        try await until { stream.suspendedSend != nil }
    }
    recorder.stop()
    #expect(mic.continuation == nil && stream.endCount == 0)
    try #require(recorder.phase == .finishing)
    stream.releaseSend()
    try await until { stream.endCount == 1 }
    #expect(stream.sent == frames)
    stream.channel.continuation.yield(event(#"{"type":"transcript.done","text":"Last words."}"#))
    try await until { recorder.phase == .idle }
    #expect(recorder.notice == nil && !recorder.meeting.interrupted)
    #expect(try store.load().first?.transcript == "[00:00:00] Last words.")
}

@Test(arguments: [false, true]) @MainActor func stopDuringRotationDrainsNextSession(duringHandshake: Bool) async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    first.autoComplete = false
    let second = MockStream(ready: false)
    second.autoComplete = false
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, rotateAfterMs: 1000)
    recorder.start { first.closed ? second : first }
    try await until { recorder.phase == .live }
    mic.continuation?.yield(Data(count: 48_000))
    try await until { first.sent.count == 1 }
    let tail = Data(repeating: 7, count: 14_400)
    mic.continuation?.yield(tail)
    try await until { first.endCount == 1 }
    if duringHandshake {
        first.channel.continuation.yield(done)
        try await until { first.closed }
    }
    recorder.stop()
    #expect(mic.continuation == nil)
    try #require(recorder.phase == .finishing)
    if !duringHandshake { first.channel.continuation.yield(done) }
    second.channel.continuation.yield(created)
    try await until { second.endCount == 1 }
    second.channel.continuation.yield(event(#"{"type":"transcript.done","text":"Across the boundary."}"#))
    try await until { recorder.phase == .idle }
    #expect(second.sent == [tail] && second.endCount == 1)
    #expect(first.endCount == 1 && mic.starts == 1)
    #expect(recorder.notice == nil && recorder.meeting.durationMs == 1300)
    #expect(recorder.meeting.transcript == "[00:00:01] Across the boundary.")
    #expect(try store.load() == [recorder.meeting])
}

@Test @MainActor func stoppedRenewalTimesOutWithCheckpoint() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let stalled = MockStream(ready: false)
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, rotateAfterMs: 1000)
    recorder.start { first.closed ? stalled : first }
    try await until { recorder.phase == .live }
    mic.continuation?.yield(Data(count: 48_000))
    try await until { first.sent.count == 1 }
    first.channel.continuation.yield(final)
    mic.continuation?.yield(Data(count: 4800))
    try await until { first.closed }
    recorder.stop()
    try #require(recorder.phase == .finishing)
    try await until(timeout: .seconds(8)) { recorder.phase == .idle }
    #expect(stalled.closed && stalled.sent.isEmpty && mic.starts == 1)
    #expect(recorder.notice?.contains("timed out") == true)
    let saved = try #require(store.load().first)
    #expect(saved.transcript == "[00:00:01] Hello.")
    #expect(saved.interrupted && saved.mayHaveGaps == true)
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
        else {
            stream.channel.continuation.finish()
            try await until { recorder.link == .reconnecting }
            #expect(recorder.phase == .live && mic.continuation != nil)
            recorder.stop()
        }
        try await until { recorder.phase == .idle }
        #expect(recorder.notice?.contains(step == 1 ? "Recording" : "Transcription") == true)
        #expect(recorder.meeting.interrupted)
        #expect(recorder.meeting.id == id)
        #expect(try store.load() == [recorder.meeting])
        #expect(stream.closed)
        #expect(mic.continuation == nil)
    }
    #expect(recorder.meeting.transcript == "[00:00:01] [Unconfirmed] Hi\n[00:00:01] Hi")
    #expect(recorder.meeting.interim == "Hi")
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

@Test func microphoneLevelHandlesSilenceClippingAndIncompleteSamples() {
    #expect(AudioWindow.level(Data()) == 0)
    #expect(AudioWindow.level(Data(count: 4800)) == 0)
    #expect(AudioWindow.level(Data([0, 128, 255])) == 10)
    #expect(AudioWindow.level(Data([0, 4])) > AudioWindow.level(Data([0, 1])))
}

@Test(arguments: [true, false]) @MainActor
func providerErrorDuringRenewalOrReconnectRetriesWithoutRestartingMic(rotation: Bool) async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let rejected = MockStream(ready: false)
    let recovered = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic,
                            rotateAfterMs: rotation ? 1000 : 60_000, retryDelay: .zero)
    var attempts = 0
    recorder.start {
        attempts += 1
        return attempts == 1 ? first : attempts == 2 ? rejected : recovered
    }
    try await until { recorder.phase == .live }
    mic.continuation?.yield(Data(count: 48_000))
    try await until { first.sent.count == 1 }
    first.channel.continuation.yield(event(#"{"type":"transcript.partial","start":0,"duration":1,"text":"Kept.","is_final":true,"speech_final":true}"#))
    try await until { recorder.meeting.hasText }
    if !rotation { first.channel.continuation.finish() }
    if !rotation { try await until { attempts == 2 } }
    let frame = Data(repeating: 4, count: 4800)
    mic.continuation?.yield(frame)
    try await until { attempts == 2 }
    rejected.channel.continuation.yield(event(#"{"type":"error","message":"busy"}"#))
    try await until { attempts == 3 && !recovered.sent.isEmpty }
    #expect(recorder.phase == .live && mic.starts == 1 && rejected.closed)
    #expect(recovered.sent == [frame] && recorder.meeting.transcript == "[00:00:00] Kept.")
    recorder.stop()
    try await until { recorder.phase == .idle }
}

@Test func informationalFramesDoNotInterruptTranscription() throws {
    var transcript = Transcript(offset: 0)
    try transcript.apply(delta)
    for frame in [created, event(#"{"type":"speech.started"}"#), event(#"{"type":"ping"}"#),
                  event(#"{"type":"transcript.partial"}"#)] {
        #expect(try !transcript.apply(frame))
    }
    #expect(transcript.interimText == "Hi")
    try transcript.apply(final)
    try transcript.apply(event(#"{"type":"transcript.done"}"#))
    #expect(transcript.done && transcript.text == "[00:00:01] Hello.")
}

@Test func overlappingFinalExtendingConfirmedSpeechIsKeptOnce() throws {
    var transcript = Transcript(offset: 0)
    try transcript.apply(event(#"{"type":"transcript.partial","start":1,"duration":2,"text":"One.","is_final":true,"speech_final":true}"#))
    let next = event(#"{"type":"transcript.partial","start":2.9,"duration":1.5,"text":"Two.","is_final":true,"speech_final":true}"#)
    #expect(try transcript.apply(next))
    #expect(try !transcript.apply(next))
    #expect(try !transcript.apply(event(#"{"type":"transcript.partial","start":3,"duration":1,"text":"Late.","is_final":true,"speech_final":true}"#)))
    #expect(transcript.confirmedThrough == 4400 && transcript.text == "[00:00:01] One.\n[00:00:02] Two.")
}

@Test @MainActor func microphoneRefusalAfterHandshakeReportsFailureWithoutClaimingCapture() async throws {
    final class RefusingMic: Microphone {
        var prepared = false
        func authorize() async throws { prepared = true }
        func start(onFailure: @escaping @MainActor @Sendable (Error) -> Void) throws -> AsyncStream<Data> {
            throw MicError.unavailable
        }
        func stop() { prepared = false }
    }
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = RefusingMic()
    let stream = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    var notices = 0
    recorder.onAlert = { if $0 == .stopped { notices += 1 } }
    recorder.start {
        #expect(mic.prepared)
        return stream
    }
    try await until { recorder.phase == .idle }
    #expect(notices == 1 && stream.closed && !mic.prepared)
    #expect(recorder.notice != nil && recorder.elapsed == 0)
    #expect(try store.load().isEmpty)
}

@Test @MainActor func interruptionDrainsCapturedSpeechAndPreservesWarning() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let stream = MockStream()
    stream.autoComplete = false
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    recorder.start { stream }
    try await until { recorder.phase == .live }
    let frame = Data(repeating: 32, count: 4800)
    mic.continuation?.yield(frame)
    mic.failure?(MicError.interrupted)
    #expect(recorder.phase == .finishing && mic.continuation == nil)
    mic.failure?(MicError.interrupted)
    try await until { stream.endCount == 1 }
    #expect(stream.sent == [frame])
    stream.channel.continuation.yield(final)
    stream.channel.continuation.yield(done)
    try await until { recorder.phase == .idle }
    let saved = try #require(store.load().first)
    #expect(saved.transcript == "[00:00:01] Hello.")
    #expect(saved.interrupted && saved.mayHaveGaps == true)
    #expect(recorder.notice?.contains("interrupted") == true)
    #expect(recorder.inputLevel == 0 && recorder.bufferedSeconds == 0)
}

@Test @MainActor func offlineMeterReportsRetainedAudioAndActualLoss() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let stream = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, retryDelay: .seconds(30))
    var alerts = [Recorder.Alert]()
    recorder.onAlert = { alerts.append($0) }
    recorder.start { stream }
    try await until { recorder.phase == .live }
    stream.channel.continuation.finish()
    try await until { recorder.link == .reconnecting }
    let frame = Data(repeating: 32, count: 48_000)
    for _ in 0..<30 { mic.continuation?.yield(frame) }
    try await until { recorder.elapsed == 30_000 }
    #expect(recorder.inputLevel > 0 && recorder.bufferedSeconds == 30 && !recorder.droppedAudio)
    #expect(alerts.isEmpty)
    for _ in 0..<3 { mic.continuation?.yield(frame) }
    try await until { recorder.elapsed == 33_000 }
    #expect(recorder.bufferedSeconds == 30 && recorder.droppedAudio)
    recorder.stop()
    #expect(recorder.phase == .idle && recorder.inputLevel == 0)
    #expect(alerts == [.audioLost])
}

@Test @MainActor func routeChangeRequiresExplicitResumeAndIgnoresStaleCallback() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic)
    var interruptions = 0
    recorder.onAlert = { if $0 == .stopped { interruptions += 1 } }
    mic.permission = false
    recorder.start { MockStream() }
    try await until { recorder.phase == .idle }
    #expect(recorder.microphoneDenied && interruptions == 0)
    mic.permission = true
    recorder.start { MockStream() }
    try await until { recorder.phase == .live }
    #expect(!recorder.microphoneDenied)
    let oldCallback = try #require(mic.failure)
    oldCallback(MicError.routeChanged)
    try await until { recorder.phase == .idle }
    #expect(recorder.notice?.contains("input changed") == true && mic.starts == 1)
    recorder.start { MockStream() }
    try await until { recorder.phase == .live }
    oldCallback(MicError.routeChanged)
    #expect(recorder.phase == .live && mic.starts == 2)
    recorder.stop()
    try await until { recorder.phase == .idle }
    #expect(interruptions == 1)
}

@Test @MainActor func stalledMicrophoneNotifiesOnceAndFinishesConnectedStream() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let stream = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: MockMic())
    var notices = 0
    recorder.onAlert = { if $0 == .stopped { notices += 1 } }
    recorder.start { stream }
    try await until { recorder.phase == .live }
    try await until(timeout: .seconds(10)) { recorder.phase == .idle }
    #expect(notices == 1 && recorder.meeting.interrupted && stream.endCount == 1)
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

@Test func delayedAndDuplicateEventsDoNotRegressLockedOrNewerText() throws {
    var transcript = Transcript(offset: 0)
    let locked = event(#"{"type":"transcript.partial","start":0,"duration":1,"text":"First","is_final":true,"speech_final":false}"#)
    let newer = event(#"{"type":"transcript.partial","start":1,"duration":1,"text":"second","is_final":false,"speech_final":false}"#)
    try transcript.apply(newer)
    try transcript.apply(locked)
    try transcript.apply(newer)
    try transcript.apply(locked)
    try transcript.apply(event(#"{"type":"transcript.partial","start":1,"duration":0.2,"text":"sec","is_final":false,"speech_final":false}"#))
    #expect(transcript.text == "[00:00:00] First second")
    #expect(transcript.confirmedText == "[00:00:00] First")
    let stitched = event(#"{"type":"transcript.partial","start":0,"duration":2,"text":"First, second.","is_final":true,"speech_final":true}"#)
    try transcript.apply(stitched)
    try transcript.apply(stitched)
    try transcript.apply(newer)
    try transcript.apply(final)
    #expect(transcript.text == "[00:00:00] First, second.")
    #expect(transcript.interimText == nil)
}

@Test @MainActor func replayReplacesOnlyUnconfirmedTextAndKeepsNewSpeech() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let second = MockStream(ready: false)
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, retryDelay: .zero)
    var attempts = 0
    recorder.start {
        attempts += 1
        if attempts == 2 { throw URLError(.notConnectedToInternet) }
        return attempts == 1 ? first : second
    }
    try await until { recorder.phase == .live }
    let confirmed = Data(repeating: 1, count: 48_000)
    let chunks = (2...9).map { Data(repeating: UInt8($0), count: 4800) }
    mic.continuation?.yield(confirmed + chunks[0])
    try await until { first.sent.count == 1 }
    first.channel.continuation.yield(event(#"{"type":"transcript.partial","start":0,"duration":1,"text":"One.","is_final":true,"speech_final":true}"#))
    first.channel.continuation.yield(delta)
    try await until { recorder.meeting.interim == "Hi" }
    let partial = try #require(store.load().first)
    #expect(partial.annotatedTranscript == "[00:00:00] One.\n[00:00:01] [Unconfirmed] Hi")
    #expect(partial.interrupted)
    let relaunchedMic = MockMic()
    let recovered = Recorder(meeting: partial, store: store, mic: relaunchedMic)
    #expect(recovered.phase == .idle && relaunchedMic.starts == 0)
    #expect(recovered.meeting == recorder.meeting)
    first.channel.continuation.finish()
    try await until { attempts == 3 && recorder.link == .reconnecting }
    for chunk in chunks.dropFirst().dropLast() { mic.continuation?.yield(chunk) }
    try await until { recorder.elapsed == 1700 }
    #expect(mic.starts == 1 && recorder.phase == .live)
    #expect(second.sent.isEmpty)
    second.channel.continuation.yield(created)
    try await until { recorder.link == .catchingUp && !second.sent.isEmpty }
    #expect(second.sent.count < chunks.count - 1)
    mic.continuation?.yield(chunks.last!)
    try await until { second.sent.count == chunks.count && recorder.link == .streaming }
    #expect(second.sent == chunks)
    let replacement = event(#"{"type":"transcript.partial","start":0,"duration":0.8,"text":"Hello again.","is_final":true,"speech_final":true}"#)
    second.channel.continuation.yield(replacement)
    second.channel.continuation.yield(replacement)
    try await until { recorder.meeting.interim == nil }
    recorder.stop()
    try await until { recorder.phase == .idle }
    #expect(first.endCount == 0 && second.endCount == 1 && mic.starts == 1)
    #expect(recorder.meeting.transcript == "[00:00:00] One.\n[00:00:01] Hello again.")
    #expect(recorder.meeting.durationMs == 1800)
    #expect(recorder.meeting.mayHaveGaps == true)
    #expect(try store.load() == [recorder.meeting])
}

@Test @MainActor func failedSendRetriesInFlightFrameAndIgnoresOldSocket() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let second = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, retryDelay: .zero)
    recorder.start { first.closed ? second : first }
    try await until { recorder.phase == .live }
    first.pauseReceive = true
    first.channel.continuation.yield(delta)
    try await until { first.suspendedReceive != nil }
    first.failSend = true
    let frame = Data(repeating: 42, count: 4800)
    mic.continuation?.yield(frame)
    try await until { second.sent == [frame] }
    second.channel.continuation.yield(event(#"{"type":"transcript.partial","start":0,"duration":0.1,"text":"Fresh","is_final":true,"speech_final":true}"#))
    try await until { recorder.meeting.transcript.hasSuffix("Fresh") }
    first.suspendedReceive?.resume(returning: final)
    recorder.stop()
    try await until { recorder.phase == .idle }
    #expect(recorder.meeting.transcript == "[00:00:00] Fresh")
    #expect(recorder.meeting.durationMs == 100 && mic.starts == 1)
}

@Test @MainActor func offlineStopCancelsRetryAndSavesOnlyTextEvenAfterOverflow() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let offline = MockStream(ready: false)
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, retryDelay: .zero)
    var attempts = 0
    recorder.start {
        attempts += 1
        return attempts == 1 ? first : offline
    }
    try await until { recorder.phase == .live }
    first.channel.continuation.yield(delta)
    try await until { recorder.meeting.interim == "Hi" }
    first.channel.continuation.finish()
    try await until { attempts == 2 }
    let frame = Data(repeating: 42, count: 4800)
    for _ in 0..<650 { mic.continuation?.yield(frame) }
    try await until { recorder.elapsed == 65_000 }
    #expect(recorder.phase == .live && recorder.link == .reconnecting)
    recorder.stop()
    #expect(recorder.phase == .idle && mic.continuation == nil && offline.closed)
    offline.channel.continuation.yield(created)
    await Task.yield()
    #expect(offline.sent.isEmpty && offline.endCount == 0 && attempts == 2 && mic.starts == 1)
    let recovered = try #require(store.load().first)
    #expect(recovered.id == recorder.meeting.id && recovered.interrupted && recovered.mayHaveGaps == true)
    #expect(recovered.durationMs == 65_000 && recovered.interim == "Hi")
    let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
    #expect(files.count == 1)
    #expect(try Data(contentsOf: files[0]).count < 1024)
    let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Meeting.Upload(meeting: recovered))) as! NSDictionary
    #expect(body["transcript"] as? String == "[00:00:01] [Unconfirmed] Hi")
    #expect(Set(body.allKeys as! [String]) == ["title", "startedAt", "durationMs", "source", "transcript", "summary"])
}

@Test func rollingWindowBoundsHoursOfAudioAndKeepsNewestFrames() throws {
    var window = AudioWindow()
    let frame = Data(count: 4800)
    for _ in 0..<72_000 { _ = window.append(frame) }
    let last = Data(repeating: 1, count: 4800)
    let overflow = window.append(last)
    #expect(overflow)
    #expect(window.oldest == (7_200_100 - 30_000) * 24)
    #expect(window.pendingMs == 30_000)
    var retained = [Data]()
    while let next = window.next {
        retained.append(next.pcm)
        window.advance(past: next)
    }
    #expect(retained.count == 300 && retained.last == last)
    #expect(retained.reduce(0) { $0 + $1.count } == 1_440_000)
}

@Test @MainActor func reconnectAfterOverflowKeepsClockAndDoesNotFlushBacklogOnStop() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let second = MockStream(ready: false)
    let recorder = Recorder(meeting: Meeting(title: "Plan"), store: store, mic: mic, retryDelay: .zero)
    recorder.start { first.closed ? second : first }
    try await until { recorder.phase == .live }
    first.channel.continuation.yield(delta)
    try await until { recorder.meeting.interim == "Hi" }
    first.channel.continuation.finish()
    try await until { recorder.link == .reconnecting }
    for i in 0..<350 { mic.continuation?.yield(Data(repeating: UInt8(i % 256), count: 4800)) }
    try await until { recorder.elapsed == 35_000 }
    second.channel.continuation.yield(created)
    try await until { !second.sent.isEmpty }
    #expect(second.sent.first == Data(repeating: 50, count: 4800))
    second.channel.continuation.yield(event(#"{"type":"transcript.partial","start":0,"duration":0.1,"text":"After.","is_final":true,"speech_final":true}"#))
    try await until { recorder.meeting.transcript.hasSuffix("After.") }
    #expect(recorder.link == .catchingUp)
    let beforeStop = second.sent.count
    recorder.stop()
    #expect(recorder.phase == .idle && second.closed && second.endCount == 0)
    await Task.yield()
    #expect(second.sent.count == beforeStop && beforeStop < 300)
    let saved = try #require(store.load().first)
    #expect(saved.mayHaveGaps == true && saved.durationMs == 35_000)
    #expect(saved.annotatedTranscript == "[00:00:01] [Unconfirmed] Hi\n[00:00:05] After.")
}

@Test @MainActor func hourLongCaptureRotatesWithoutFinalAudioUpload() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let mic = MockMic()
    let first = MockStream()
    let second = MockStream()
    let recorder = Recorder(meeting: Meeting(title: "Long"), store: store, mic: mic)
    recorder.start { first.closed ? second : first }
    try await until { recorder.phase == .live }
    first.channel.continuation.yield(final)
    let frame = Data(count: 48_000)
    let end = ContinuousClock.now.advanced(by: .seconds(20))
    for n in 1...3600 {
        mic.continuation?.yield(frame)
        while first.sent.count + second.sent.count < n {
            guard ContinuousClock.now < end else { throw TranscriptionError.timeout }
            await Task.yield()
        }
    }
    #expect(first.sent.count == 3300 && second.sent.count == 300)
    second.channel.continuation.yield(final)
    try await until { recorder.meeting.transcript.contains("[00:55:01]") }
    recorder.stop()
    try await until { recorder.phase == .idle }
    #expect(first.sent.count == 3300 && second.sent.count == 300)
    #expect(first.endCount == 1 && second.endCount == 1 && mic.starts == 1)
    #expect(recorder.meeting.durationMs == 3_600_000)
    #expect(recorder.meeting.transcript == "[00:00:01] Hello.\n[00:55:01] Hello.")
    #expect(try store.load() == [recorder.meeting])
}
