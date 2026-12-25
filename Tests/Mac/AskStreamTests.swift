import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import quill

/// Synthetic provider streams. They were written by hand from the public
/// wire formats (OpenAI-compatible chat completion chunks for xAI, Messages
/// events for Anthropic); none of this was captured from a live provider.
enum AskStreams {
    static let xai = #"""
    data: {"id":"synthetic-1","object":"chat.completion.chunk","created":1766620800,"model":"grok-4.5","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}

    data: {"id":"synthetic-1","object":"chat.completion.chunk","created":1766620800,"model":"grok-4.5","choices":[{"index":0,"delta":{"reasoning_content":"Looking at the seating turns."},"finish_reason":null}]}

    data: {"id":"synthetic-1","object":"chat.completion.chunk","created":1766620800,"model":"grok-4.5","choices":[{"index":0,"delta":{"content":"The first two rows are held for "},"finish_reason":null}]}

    : keep-alive comment

    data: {"id":"synthetic-1","object":"chat.completion.chunk","created":1766620800,"model":"grok-4.5","choices":[{"index":0,"delta":{"content":"accessible seating — décor stays low [T4].\nDoors open at dusk [T5]."},"finish_reason":null}]}

    data: {"id":"synthetic-1","object":"chat.completion.chunk","created":1766620800,"model":"grok-4.5","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

    data: {"id":"synthetic-1","object":"chat.completion.chunk","created":1766620800,"model":"grok-4.5","choices":[],"usage":{"prompt_tokens":412,"completion_tokens":21,"total_tokens":433}}

    data: [DONE]


    """#

    static let anthropic = #"""
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_synthetic","type":"message","role":"assistant","model":"claude-sonnet-5","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":412,"output_tokens":1}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Looking at the seating turns."}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: content_block_start
    data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}

    event: ping
    data: {"type": "ping"}

    event: content_block_delta
    data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"The first two rows are held for "}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"accessible seating — décor stays low [T4].\nDoors open at dusk [T5]."}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":1}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":21}}

    event: message_stop
    data: {"type":"message_stop"}


    """#

    static let answer = "The first two rows are held for accessible seating — décor stays low [T4].\nDoors open at dusk [T5]."

    static func stream(_ provider: SummaryDestination) -> String { provider == .xai ? xai : anthropic }

    /// Decode chunks; returns the text, whether the stream finished, and whether it was cut short.
    static func read(_ provider: SummaryDestination, _ chunks: [Data]) throws -> (text: String, finished: Bool, truncated: Bool) {
        var decoder = AskDecoder(provider)
        var text = "", finished = false, truncated = false
        func take(_ events: [AskEvent]) {
            for event in events {
                switch event {
                case .text(let part): text += part
                case .finished(let short): finished = true; truncated = short
                }
            }
        }
        for chunk in chunks { take(try decoder.feed(chunk)) }
        take(try decoder.end())
        return (text, finished, truncated)
    }
}

struct AskStreamTests {
    @Test(arguments: [SummaryDestination.xai, .anthropic])
    func decodesAStreamHoweverItIsChunked(provider: SummaryDestination) throws {
        let bytes = Data(AskStreams.stream(provider).utf8)
        let whole = try AskStreams.read(provider, [bytes])
        #expect(whole.text == AskStreams.answer && whole.finished && !whole.truncated)
        #expect(try AskStreams.read(provider, bytes.map { Data([$0]) }).text == AskStreams.answer)
        // Every two-chunk split, which cuts lines, JSON and the multi-byte "—" and "é" at every offset.
        for cut in 1..<bytes.count {
            let split = try AskStreams.read(provider, [bytes.prefix(cut), bytes.suffix(from: cut)].map { Data($0) })
            #expect(split.text == AskStreams.answer && split.finished, "cut at \(cut)")
        }
        // Some transports drop the blank separator lines or use CRLF; neither matters.
        let dense = AskStreams.stream(provider).split(separator: "\n").joined(separator: "\n") + "\n"
        #expect(try AskStreams.read(provider, [Data(dense.utf8)]).text == AskStreams.answer)
        let crlf = AskStreams.stream(provider).replacingOccurrences(of: "\n", with: "\r\n")
        #expect(try AskStreams.read(provider, [Data(crlf.utf8)]).text == AskStreams.answer)
    }

    @Test func reportsAnAnswerCutShortByTheLengthLimit() throws {
        let xai = AskStreams.xai.replacingOccurrences(of: #""finish_reason":"stop""#, with: #""finish_reason":"length""#)
        #expect(try AskStreams.read(.xai, [Data(xai.utf8)]).truncated)
        let anthropic = AskStreams.anthropic.replacingOccurrences(of: #""stop_reason":"end_turn""#, with: #""stop_reason":"max_tokens""#)
        #expect(try AskStreams.read(.anthropic, [Data(anthropic.utf8)]).truncated)
    }

    @Test(arguments: [SummaryDestination.xai, .anthropic])
    func aDroppedConnectionIsNotACompleteAnswer(provider: SummaryDestination) throws {
        let stream = AskStreams.stream(provider)
        let marker = provider == .xai ? "data: [DONE]" : "event: message_stop"
        let cut = String(stream[..<stream.range(of: marker)!.lowerBound])
        #expect(throws: AskError.interrupted) { try AskStreams.read(provider, [Data(cut.utf8)]) }
        #expect(throws: AskError.interrupted) { try AskStreams.read(provider, []) }
        // Text that arrived before the drop was still delivered.
        var decoder = AskDecoder(provider)
        #expect(try decoder.feed(Data(cut.utf8)).contains(.text("The first two rows are held for ")))
        #expect(!decoder.finished)
    }

    @Test func surfacesErrorsSentInsideAStream() {
        let overloaded = """
        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Partial"}}

        event: error
        data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}

        """
        #expect(throws: AskError.provider("Overloaded")) { try AskStreams.read(.anthropic, [Data(overloaded.utf8)]) }
        #expect(AskError.provider("Overloaded").transient)
        let xai = "data: {\"error\":{\"message\":\"The model is unavailable\",\"code\":503}}\n\n"
        #expect(throws: AskError.provider("The model is unavailable")) { try AskStreams.read(.xai, [Data(xai.utf8)]) }
        #expect(throws: AskError.provider("bad request")) { try AskStreams.read(.xai, [Data("data: {\"error\":\"bad request\"}\n".utf8)]) }
    }

    @Test func ignoresNoiseAndAnythingAfterTheEnd() throws {
        let noisy = "retry: 3000\nid: 7\ndata: not json\ndata: {\"choices\":[]}\ndata: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\ndata: [DONE]\ndata: {\"choices\":[{\"delta\":{\"content\":\" again\"}}]}\n"
        let result = try AskStreams.read(.xai, [Data(noisy.utf8)])
        #expect(result.text == "Hi" && result.finished)
    }

    @Test func errorsReadPlainly() {
        #expect(AskError.http(429, "slow down").transient && AskError.http(529, "").transient && AskError.interrupted.transient)
        #expect(!AskError.http(401, "bad key").transient && !AskError.http(400, "x").transient && !AskError.network("offline").transient)
        #expect(!AskError.off.transient && !AskError.missingKey(.xai).transient && !AskError.empty.transient)
        #expect(AskError.http(401, "bad key").message.contains("Settings"))
        #expect(AskError.missingKey(.anthropic).message.contains("Anthropic"))
        #expect(AskError.detail(Data(#"{"error":{"type":"x","message":"Invalid\nkey"}}"#.utf8)) == "Invalid key")
        #expect(AskError.detail(Data(#"{"error":"Nope"}"#.utf8)) == "Nope")
        #expect(AskError.detail(Data(String(repeating: "x", count: 900).utf8)).count == 300)
        for error in [AskError.off, .missingKey(.xai), .http(500, "boom"), .http(404, ""), .provider(""), .interrupted, .network(""), .empty] {
            #expect(!error.message.isEmpty)
        }
    }
}

/// Serves canned responses to AskProvider without touching the network.
/// Only requests carrying one of this test file's made-up keys are handled.
final class AskStub: URLProtocol {
    struct Reply { var status = 200; var chunks = [Data]() }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies = [String: Reply]()
    nonisolated(unsafe) private static var bodies = [String: Data]()

    static func provider(_ destination: SummaryDestination, reply: Reply) -> AskProvider {
        let key = "ask-stub-\(UUID().uuidString)"
        lock.withLock { replies[key] = reply }
        return AskProvider(destination: destination, model: "fixture-model", apiKey: key) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [AskStub.self]
            return configuration
        }
    }

    private static func key(_ request: URLRequest) -> String? {
        let value = request.value(forHTTPHeaderField: "x-api-key")
            ?? request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        return value.flatMap { key in lock.withLock { replies[key] == nil ? nil : key } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let key = Self.key(request), let reply = Self.lock.withLock({ Self.replies[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct AskProviderTests {
    private let packet = AskPacket(system: "System rules", messages: [
        AskMessage(role: .user, text: "Earlier question"), AskMessage(role: .assistant, text: "Earlier answer"),
        AskMessage(role: .user, text: "Material and question"),
    ], refs: [:])

    @Test func browsingNeverBuildsAProviderRequest() {
        EngineAccess.$scoped.withValue(true) {
            for provider in [SummaryDestination.xai, .anthropic] {
                #expect(throws: EngineAccess.BrowseOnly.self) {
                    try AskProvider(destination: provider, model: "test", apiKey: "test").request(packet)
                }
            }
        }
    }

    @Test func buildsTheXAIRequest() throws {
        let request = try AskProvider(destination: .xai, model: "grok-4.5", apiKey: "k-test").request(packet)
        #expect(request.url?.absoluteString == "https://api.x.ai/v1/chat/completions" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer k-test")
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "grok-4.5" && body["stream"] as? Bool == true)
        #expect(body["max_tokens"] as? Int == AskBudget.answer)
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages.map { $0["role"] } == ["system", "user", "assistant", "user"])
        #expect(messages[0]["content"] == "System rules" && messages[3]["content"] == "Material and question")
        #expect(!String(decoding: request.httpBody!, as: UTF8.self).contains("k-test"))
    }

    @Test func buildsTheAnthropicRequest() throws {
        let request = try AskProvider(destination: .anthropic, model: "claude-sonnet-5", apiKey: "k-test").request(packet)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "k-test")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["system"] as? String == "System rules" && body["stream"] as? Bool == true)
        #expect((body["messages"] as? [[String: String]])?.map { $0["role"] } == ["user", "assistant", "user"])
        #expect(throws: AskError.off) { try AskProvider(destination: .disabled, model: "", apiKey: "").request(packet) }
    }

    @Test(arguments: [SummaryDestination.xai, .anthropic])
    func streamsAnAnswerThroughTheTransport(provider: SummaryDestination) async throws {
        let bytes = Data(AskStreams.stream(provider).utf8)
        let chunks = stride(from: 0, to: bytes.count, by: 97).map { Data(bytes[$0..<min($0 + 97, bytes.count)]) }
        var text = "", finished = false
        for try await event in AskStub.provider(provider, reply: .init(chunks: chunks)).answer(packet) {
            switch event {
            case .text(let part): text += part
            case .finished: finished = true
            }
        }
        #expect(text == AskStreams.answer && finished)
    }

    @Test func turnsHTTPFailuresIntoErrors() async {
        func failure(_ reply: AskStub.Reply) async -> AskError? {
            do {
                for try await _ in AskStub.provider(.anthropic, reply: reply).answer(packet) {}
                return nil
            } catch {
                return error as? AskError
            }
        }
        let unauthorized = Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8)
        #expect(await failure(.init(status: 401, chunks: [unauthorized])) == .http(401, "invalid x-api-key"))
        #expect(await failure(.init(status: 529, chunks: [Data("overloaded".utf8)])) == .http(529, "overloaded"))
        #expect(await failure(.init(status: 200, chunks: [Data("data: {\"type\":\"ping\"}\n\n".utf8)])) == .interrupted)
    }
}

struct AskStoreTests {
    @Test func roundTripsAndClears() throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("pilot")
        let store = AskStore.meeting(dir)
        #expect(store.read() == AskChat())
        var chat = AskChat()
        var exchange = AskChat.Exchange(question: "Seating?")
        exchange.at = Date(timeIntervalSince1970: 1_780_000_000)
        exchange.answer = "Held [T4]."
        exchange.provider = "anthropic"
        exchange.model = "claude-sonnet-5"
        exchange.citations = [.init(turn: 4, start_ms: 41_000)]
        chat.exchanges = [exchange]
        try store.write(chat)
        #expect(store.read() == chat)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        #expect(json["version"] as? Int == 1 && (json["exchanges"] as? [[String: Any]])?.first?["at"] as? String == "2026-05-28T20:26:40Z")
        #expect(store.read().exchanges[0].refs == [AskRef(turn: 4): 41_000])
        chat.exchanges = []
        try store.write(chat)
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test func toleratesOtherVersionsAndDamage() throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let store = AskStore.meeting(try folder.meeting("pilot"))
        try Data(#"{"version":1,"future":true,"exchanges":[{"question":"Q","extra":1}]}"#.utf8).write(to: store.url)
        #expect(store.read().exchanges.map(\.question) == ["Q"])
        try Data(#"{"version":2,"exchanges":[{"question":"Q"}]}"#.utf8).write(to: store.url)
        #expect(store.read() == AskChat())
        try Data("garbage".utf8).write(to: store.url)
        #expect(store.read() == AskChat())
        try Data(count: (1 << 20) + 1).write(to: store.url)
        #expect(store.read() == AskChat())
        #expect(store.load() == nil)
        var chat = AskChat()
        chat.exchanges = (0..<230).map { AskChat.Exchange(question: "Q\($0)") }
        try store.write(chat)
        #expect(store.read().exchanges.count == 200 && store.read().exchanges.first?.question == "Q30")
        // Long answers are bounded by size, so what is written can always be read back.
        chat.exchanges = (0..<200).map { index in
            var exchange = AskChat.Exchange(question: "Q\(index)")
            exchange.answer = String(repeating: "A long synthetic answer. ", count: 300)
            exchange.citations = (1...8).map { .init(turn: $0, start_ms: $0 * 1_000) }
            return exchange
        }
        try store.write(chat)
        let size = try FileManager.default.attributesOfItem(atPath: store.url.path)[.size] as? Int ?? 0
        let saved = try #require(store.load())
        #expect(size <= AskStore.bytes)
        #expect(saved.exchanges.count > 60 && saved.exchanges.last?.question == "Q199")
    }

    @Test func theLibraryConversationIsPrivateToTheUser() throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let store = AskStore(url: folder.root.appendingPathComponent("ask/library.json"), privately: true)
        var chat = AskChat()
        chat.exchanges = [AskChat.Exchange(question: "Q")]
        chat.meetings = ["courtyard"]
        try store.write(chat)
        #expect(store.read() == chat)
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}
