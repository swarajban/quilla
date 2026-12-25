import Foundation
import Synchronization
import Testing
@testable import quill

private final class FakeSpeech: LiveSpeechClient, @unchecked Sendable {
    let events = Mutex([String]())
    let rate: Int
    let final: [String]
    var onLocked: (Double, [TimedWord]) -> Void = { _, _ in }

    init(rate: Int, final: [String] = []) {
        self.rate = rate
        self.final = final
    }

    var log: [String] { events.withLock { $0 } }
    func start() { events.withLock { $0.append("start") } }
    func send(_ data: Data) { events.withLock { $0.append("audio \(data.count)") } }
    func cancel() { events.withLock { $0.append("cancel") } }
    func lock(_ words: [String]) {
        onLocked(0, words.map { TimedWord(text: $0, start: 0, end: 0) })
    }

    func finish() async {
        events.withLock { $0.append("finish") }
        try? await Task.sleep(for: .milliseconds(20))
        lock(final)
    }
}

private final class Factory: Sendable {
    let made = Mutex([FakeSpeech]())
    let final: [String]
    init(final: [String] = []) { self.final = final }

    func stream(rate: @escaping @Sendable () -> Int) -> DictationStream {
        DictationStream(sampleRate: rate) { rate in
            let client = FakeSpeech(rate: rate, final: self.final)
            self.made.withLock { $0.append(client) }
            return client
        }
    }
}

@Test func everyBufferHandedOverBeforeReleaseReachesTheProviderBeforeTheEnd() async throws {
    let factory = Factory(final: ["tail."])
    let asked = Mutex(0)
    // The microphone has no format for the first buffer: it is dropped and
    // nothing connects until the next one.
    let stream = factory.stream {
        asked.withLock { count in
            count += 1
            return count == 1 ? 0 : 24_000
        }
    }
    stream.send(Data(count: 999))
    for size in 1...200 { stream.send(Data(count: size)) }
    let words = await stream.finish()
    let client = try #require(factory.made.withLock { $0 }.first)
    #expect(factory.made.withLock { $0 }.count == 1 && client.rate == 24_000)
    #expect(client.log == ["start"] + (1...200).map { "audio \($0)" } + ["finish"])
    #expect(words.map(\.text) == ["tail."])

    // After release: late audio and late provider words go nowhere.
    stream.send(Data(count: 9))
    client.lock(["late"])
    #expect(await stream.finish().isEmpty)
    #expect(client.log.count == 202 && factory.made.withLock { $0 }.count == 1)
}

@Test func wordsFromOneDictationNeverReachTheNext() async throws {
    let factory = Factory()
    let first = factory.stream { 16_000 }
    first.send(Data(count: 4))
    #expect(await first.finish().isEmpty)
    let earlier = try #require(factory.made.withLock { $0 }.first)

    let second = factory.stream { 16_000 }
    second.send(Data(count: 4))
    earlier.lock(["previous", "dictation"])
    let words = await second.finish()
    #expect(words.isEmpty)
    let later = try #require(factory.made.withLock { $0 }.last)
    later.lock(["too", "late"])
    #expect(await second.finish().isEmpty)
}

@Test func cancelledDictationClosesItsConnectionAndKeepsNothing() async throws {
    let factory = Factory()
    let stream = factory.stream { 48_000 }
    stream.send(Data(count: 4))
    for _ in 0..<200 where factory.made.withLock({ $0 }).first?.log.count != 2 { try await Task.sleep(for: .milliseconds(5)) }
    let client = try #require(factory.made.withLock { $0 }.first)
    client.lock(["spoken"])
    stream.cancel()
    client.lock(["after"])
    stream.send(Data(count: 4))
    #expect(await stream.finish().isEmpty)
    #expect(client.log == ["start", "audio 4", "cancel"])
    #expect(factory.made.withLock { $0 }.count == 1)

    // Cancelled before any audio: no connection is ever opened.
    let unused = factory.stream { 48_000 }
    unused.cancel()
    unused.send(Data(count: 4))
    #expect(await unused.finish().isEmpty)
    #expect(factory.made.withLock { $0 }.count == 1)
}
