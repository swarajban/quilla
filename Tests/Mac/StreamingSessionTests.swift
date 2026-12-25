import Foundation
import Synchronization
import Testing
@testable import quill

@Test func confirmedWordsCountAsSpeechHoweverQuietTheRoom() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    func advance(_ seconds: TimeInterval) { clock.withLock { $0 += seconds } }
    let session = StreamingSession(dir: dir, meet: false, previousVoices: 0, now: { clock.withLock { $0 } }) { true }
    #expect(session.idleSeconds == nil)
    _ = session.attach(track: "mic.caf") { 0 }
    _ = session.attach(track: "system.caf") { 0 }
    #expect(session.idleSeconds == 0)

    // Four minutes below the level threshold, but the provider keeps
    // confirming words from a far microphone: not idle.
    advance(240)
    #expect(session.idleSeconds == 240)
    session.locked([TimedWord(text: "Quiet", start: 0.2, end: 0.5), TimedWord(text: "voice.", start: 0.6, end: 1.0)],
                   base: 238, track: "mic.caf")
    #expect(session.idleSeconds == 0)
    advance(30)
    // An event with no words is not speech.
    session.locked([], base: 268, track: "system.caf")
    #expect(session.idleSeconds == 30)

    let live = session.liveSegments()
    #expect(live.map(\.text) == ["Quiet voice."] && live.first?.speaker == "me" && live.first?.start == 238.2)
    session.cancel()
    let saved = try #require(StreamingIndex.read(from: dir)?["mic.caf"])
    #expect(saved.words.map(\.text) == ["Quiet", "voice."] && saved.words.first?.start == 238.2)
}
