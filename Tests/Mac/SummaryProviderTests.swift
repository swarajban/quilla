import Foundation
import Testing
@testable import quill

/// The providers' wire formats, written out by hand from their public
/// documentation. No request in this file leaves the process.
@Suite(.serialized) struct SummaryProviderTests {
    static let xaiStream = [
        #"data: {"id":"1","choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}"#,
        ##"data: {"id":"1","choices":[{"index":0,"delta":{"content":"# Courtyard pilot\n\n## Summ"}}]}"##,
        #"data: {"id":"1","choices":[{"index":0,"delta":{"content":"ary\nThree nights in June — café seating."}}]}"#,
        #"data: {"id":"1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"total_tokens":9}}"#,
        "data: [DONE]",
    ]
    static let anthropicStream = [
        "event: message_start\n" + #"data: {"type":"message_start","message":{"id":"m","content":[],"stop_reason":null}}"#,
        "event: content_block_start\n" + #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        "event: ping\n" + #"data: {"type":"ping"}"#,
        "event: content_block_delta\n" + ##"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"# Courtyard pilot\n\n## Summ"}}"##,
        "event: content_block_delta\n" + #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ary\nThree nights in June — café seating."}}"#,
        "event: content_block_stop\n" + #"data: {"type":"content_block_stop","index":0}"#,
        "event: message_delta\n" + #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":9}}"#,
        "event: message_stop\n" + #"data: {"type":"message_stop"}"#,
    ]
    static let text = "# Courtyard pilot\n\n## Summary\nThree nights in June — café seating."

    private func provider(_ api: ChatProvider.API, _ transport: ScriptedTransport, sleeps: Recorder<Double>? = nil) -> ChatProvider {
        ChatProvider.setStreams(true, for: api)
        var provider = ChatProvider(api: api, model: "synthetic-model", apiKey: "synthetic-key")
        provider.transport = transport
        provider.sleep = { sleeps?.add($0) }
        return provider
    }

    @Test(arguments: [1, 2, 3, 7, 23, 4096])
    func readsAStreamHoweverItIsCut(_ size: Int) async throws {
        for (api, lines) in [(ChatProvider.API.xai, Self.xaiStream), (.anthropic, Self.anthropicStream)] {
            let transport = ScriptedTransport { _ in .stream(lines, every: size) }
            let seen = Recorder<String>()
            let completion = try await provider(api, transport).complete(system: "S", user: "U") { seen.add($0) }
            #expect(completion == Completion(text: Self.text))
            let drafts = seen.values
            #expect(drafts.last == Self.text && (drafts.count >= 2 || size > 400))
            #expect(zip(drafts, drafts.dropFirst()).allSatisfy { $1.hasPrefix($0) && $1.count > $0.count })
            #expect(transport.streamed == [true])
        }
    }

    @Test func readsCarriageReturnsAndIgnoresWhatItDoesNotKnow() {
        var reader = StreamReader(api: .xai)
        let stream = ": keep-alive\r\nevent: unknown\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\r\n\r\ndata: not json\r\n"
            + "data:{\"choices\":[{\"delta\":{\"content\":\"b\",\"reasoning_content\":\"hidden\"}}]}\r\ndata: {\"choices\":[]}\r\n"
        let grew = reader.read(Data(stream.utf8))
        #expect(grew && reader.completion.text == "ab" && reader.events == 3 && reader.failure == nil)
        let partial = reader.read(Data("data: {\"choices\":[{\"delta\":{\"content\":\"c\"}}]}".utf8))
        let finished = reader.read(Data("\n".utf8))
        #expect(!partial && finished && reader.completion.text == "abc")
    }

    @Test func sendsWhatEachProviderExpects() async throws {
        let xai = ScriptedTransport { _ in .stream(Self.xaiStream) }
        _ = try await provider(.xai, xai).complete(system: "S", user: "U", progress: nil)
        var request = try #require(xai.requests.first)
        #expect(request.url?.absoluteString == "https://api.x.ai/v1/chat/completions" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-key")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        var body = try #require(xai.bodies.first)
        #expect(Set(body.keys) == ["model", "max_tokens", "messages", "stream"])
        #expect(body["model"] as? String == "synthetic-model" && body["max_tokens"] as? Int == 8192)
        #expect(body["messages"] as? [[String: String]] == [["role": "system", "content": "S"], ["role": "user", "content": "U"]])

        let anthropic = ScriptedTransport { _ in .stream(Self.anthropicStream) }
        _ = try await provider(.anthropic, anthropic).complete(system: "S", user: "U", progress: nil)
        request = try #require(anthropic.requests.first)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "synthetic-key")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        body = try #require(anthropic.bodies.first)
        #expect(Set(body.keys) == ["model", "max_tokens", "system", "messages", "stream"])
        #expect(body["system"] as? String == "S" && body["messages"] as? [[String: String]] == [["role": "user", "content": "U"]])
    }

    @Test func aStreamItCannotReadFallsBackToAWholeReplyOnceForTheRun() async throws {
        let whole = ScriptedTransport.Reply.json(
            200, ["choices": [["message": ["role": "assistant", "content": Self.text], "finish_reason": "stop"]]])
        let transport = ScriptedTransport { call in
            call == 1 ? ScriptedTransport.Reply(chunks: [Data("event: mystery\npayload: ???\n\n".utf8)]) : whole
        }
        let seen = Recorder<String>()
        let provider = provider(.xai, transport)
        #expect(try await provider.complete(system: "S", user: "U") { seen.add($0) }.text == Self.text)
        #expect(try await provider.complete(system: "S", user: "U", progress: nil).text == Self.text)
        #expect(transport.streamed == [true, false, false])
        #expect(Set(try #require(transport.bodies.last).keys) == ["model", "max_tokens", "messages"])
        #expect(seen.values == ["", Self.text])
        #expect(!ChatProvider.streams(.xai) && ChatProvider.streams(.anthropic))
        ChatProvider.setStreams(true, for: .xai)
    }

    @Test func aPageThatWasNeverTheProviderDoesNotTurnStreamingOff() async throws {
        let portal = ScriptedTransport { _ in .init(chunks: [Data("<html>Sign in to the hotel Wi-Fi</html>".utf8)]) }
        await #expect(throws: Summarizer.SummaryError.emptyResponse) {
            try await provider(.xai, portal).complete(system: "S", user: "U", progress: nil)
        }
        #expect(portal.streamed == [true, false] && ChatProvider.streams(.xai))
    }

    @Test func aNullErrorFieldInAChunkIsNotAnError() async throws {
        let transport = ScriptedTransport { _ in .stream([
            ###"data: {"error":null,"choices":[{"delta":{"content":"# Courtyard pilot\n\n## Summary\nThree nights in June — café seating."}}]}"###,
            #"data: {"error":null,"choices":[{"delta":{},"finish_reason":"stop"}]}"#, "data: [DONE]",
        ]) }
        #expect(try await provider(.xai, transport).complete(system: "S", user: "U", progress: nil).text == Self.text)
        #expect(transport.requests.count == 1)
    }

    @Test func aNonsenseRetryAfterIsIgnoredNotSleptOn() async throws {
        for nonsense in [Double.nan, .infinity, -5, 0] {
            let sleeps = Recorder<Double>()
            let transport = ScriptedTransport { call in
                call == 1 ? .json(503, ["error": "busy"], retryAfter: nonsense) : .stream(Self.xaiStream)
            }
            _ = try await provider(.xai, transport, sleeps: sleeps).complete(system: "S", user: "U", progress: nil)
            #expect(sleeps.values == [2])
        }
    }

    @Test func aProviderThatIgnoresStreamingStillAnswersInOneRequest() async throws {
        let whole = ScriptedTransport.Reply.json(200, [
            "content": [["type": "thinking", "thinking": "…"], ["type": "text", "text": "# Courtyard pilot\n\n"],
                        ["type": "text", "text": "## Summary\nThree nights in June — café seating."]],
            "stop_reason": "max_tokens",
        ])
        let transport = ScriptedTransport { _ in whole }
        let completion = try await provider(.anthropic, transport).complete(system: "S", user: "U", progress: nil)
        #expect(completion == Completion(text: Self.text, truncated: true))
        #expect(transport.streamed == [true] && ChatProvider.streams(.anthropic))
    }

    @Test func noticesWhenTheProviderRanOutOfRoom() async throws {
        let cut = ScriptedTransport { _ in .stream([
            ###"data: {"choices":[{"delta":{"content":"## Summary\nThree"}}]}"###,
            #"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#, "data: [DONE]",
        ]) }
        #expect(try await provider(.xai, cut).complete(system: "S", user: "U", progress: nil)
            == Completion(text: "## Summary\nThree", truncated: true))

        let nothing = ScriptedTransport { _ in .stream([
            #"data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#, #"data: {"type":"message_stop"}"#,
        ]) }
        await #expect(throws: Summarizer.SummaryError.outOfTokens) {
            try await provider(.anthropic, nothing).complete(system: "S", user: "U", progress: nil)
        }
        let silent = ScriptedTransport { _ in .stream([#"data: {"type":"message_stop"}"#]) }
        await #expect(throws: Summarizer.SummaryError.emptyResponse) {
            try await provider(.anthropic, silent).complete(system: "S", user: "U", progress: nil)
        }
        #expect(nothing.requests.count == 1 && silent.requests.count == 1)
    }

    @Test func retriesWhatCanRecoverAndWaitsAsAsked() async throws {
        let sleeps = Recorder<Double>()
        let seen = Recorder<String>()
        let transport = ScriptedTransport { call in
            switch call {
            case 1: throw URLError(.networkConnectionLost)
            case 2: return .json(529, ["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]], retryAfter: 12)
            default: return .stream(Self.anthropicStream)
            }
        }
        let completion = try await provider(.anthropic, transport, sleeps: sleeps).complete(system: "S", user: "U") { seen.add($0) }
        #expect(completion.text == Self.text && sleeps.values == [2, 12])
        #expect(transport.requests.count == 3)
        #expect(seen.values.prefix(2) == ["", ""] && seen.values.last == Self.text)

        let patient = Recorder<Double>()
        let limited = ScriptedTransport { call in
            call < 3 ? .json(429, ["error": ["message": "Too many requests"]], retryAfter: call == 1 ? 600 : nil) : .stream(Self.xaiStream)
        }
        _ = try await provider(.xai, limited, sleeps: patient).complete(system: "S", user: "U", progress: nil)
        #expect(patient.values == [30, 8])
    }

    @Test func aStreamThatJustStopsIsNotTakenForAWholeSummary() async throws {
        let whole = ScriptedTransport.Reply.json(200, ["content": [["type": "text", "text": Self.text]], "stop_reason": "end_turn"])
        let transport = ScriptedTransport { call in call == 1 ? .stream(Array(Self.anthropicStream.prefix(4))) : whole }
        let completion = try await provider(.anthropic, transport).complete(system: "S", user: "U", progress: nil)
        #expect(completion == Completion(text: Self.text) && transport.streamed == [true, false])
        ChatProvider.setStreams(true, for: .anthropic)

        for lines in [Array(Self.xaiStream.dropLast()), Array(Self.xaiStream.prefix(3)) + ["data: [DONE]"]] {
            let complete = ScriptedTransport { _ in .stream(lines) }
            #expect(try await provider(.xai, complete).complete(system: "S", user: "U", progress: nil).text == Self.text)
            #expect(complete.requests.count == 1)
        }
    }

    @Test func aRequestThatTimedOutIsNotSentAgain() async throws {
        let sleeps = Recorder<Double>()
        let transport = ScriptedTransport { _ in throw URLError(.timedOut) }
        do {
            _ = try await provider(.xai, transport, sleeps: sleeps).complete(system: "S", user: "U", progress: nil)
            Issue.record("expected a failure")
        } catch let error as Summarizer.SummaryError {
            guard case .unreachable = error else { Issue.record("\(error)"); return }
        }
        #expect(transport.requests.count == 1 && sleeps.values.isEmpty)
    }

    @Test func aMidStreamErrorIsRetriedFromTheStart() async throws {
        let sleeps = Recorder<Double>()
        let transport = ScriptedTransport { call in
            call == 1 ? .stream([Self.anthropicStream[3], "event: error\n" + #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#])
                : .stream(Self.anthropicStream)
        }
        let completion = try await provider(.anthropic, transport, sleeps: sleeps).complete(system: "S", user: "U", progress: nil)
        #expect(completion.text == Self.text && sleeps.values == [2])
    }

    @Test func givesUpAfterThreeAttemptsWithTheLastReason() async throws {
        let sleeps = Recorder<Double>()
        let down = ScriptedTransport { _ in .json(503, ["code": "unavailable", "error": "upstream unavailable for Harbor Street"]) }
        await #expect(throws: Summarizer.SummaryError.requestFailed(503, "unavailable")) {
            try await provider(.xai, down, sleeps: sleeps).complete(system: "S", user: "U", progress: nil)
        }
        #expect(down.requests.count == 3 && sleeps.values == [2, 8])

        let offline = ScriptedTransport { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await provider(.xai, offline).complete(system: "S", user: "U", progress: nil)
            Issue.record("expected a failure")
        } catch let error as Summarizer.SummaryError {
            guard case .unreachable = error else { Issue.record("\(error)"); return }
            #expect(error.advice == "Couldn’t reach the provider. Check the connection and try again.")
        }
        #expect(offline.requests.count == 3)
    }

    /// A provider's message can quote the request back, so only the status
    /// and the provider's own error code ever reach a log or the person.
    @Test(arguments: [
        (400, "invalid_request_error", "max_tokens must be at least 1 for Harbor Street", "summary request failed (HTTP 400, invalid_request_error)"),
        (401, "invalid_api_key", "Incorrect API key provided: sk-synthetic", "the summary provider rejected the API key (HTTP 401, invalid_api_key)"),
        (404, "model_not_found", "The model Harbor does not exist", "the summary provider does not know this model (HTTP 404, model_not_found); check summary.model"),
        (429, "insufficient_quota", "You exceeded your current quota, please check your plan and billing details",
         "the summary provider is rate limiting this key or the account is out of credit (HTTP 429, insufficient_quota)"),
        (400, "A sentence is not a code", "Harbor Street", "summary request failed (HTTP 400)"),
    ])
    func aRefusalIsFinalAndSaysWhatToDo(_ status: Int, _ code: String, _ message: String, _ description: String) async throws {
        let sleeps = Recorder<Double>()
        let reply = ScriptedTransport.Reply.json(status, ["error": ["message": message, "type": code]])
        let transport = ScriptedTransport { _ in reply }
        do {
            _ = try await provider(.xai, transport, sleeps: sleeps).complete(system: "S", user: "U", progress: nil)
            Issue.record("expected a failure")
        } catch let error as Summarizer.SummaryError {
            #expect("\(error)" == description)
            #expect(!"\(error)".contains("Harbor") && !"\(error)".contains("sk-synthetic"))
            #expect(!error.advice.isEmpty && !error.advice.contains("Harbor") && !error.isTooLong)
        }
        #expect(transport.requests.count == 1 && sleeps.values.isEmpty)
    }

    @Test(arguments: [
        (400, #"{"error":{"type":"invalid_request_error","message":"prompt is too long: 250000 tokens > 200000 maximum"}}"#),
        (400, #"{"code":"Client specified an invalid argument","error":"This model's maximum prompt length is 131072 but the request contains 200000 tokens."}"#),
        (413, "<html>Request Entity Too Large</html>"),
    ])
    func aRefusalForSizeIsRecognizedInEitherDialect(_ status: Int, _ body: String) async throws {
        let transport = ScriptedTransport { _ in .init(status: status, chunks: [Data(body.utf8)]) }
        do {
            _ = try await provider(.anthropic, transport).complete(system: "S", user: "U", progress: nil)
            Issue.record("expected a failure")
        } catch let error as Summarizer.SummaryError {
            #expect(error.isTooLong && !"\(error)".contains("prompt"))
        }
        #expect(transport.requests.count == 1)
    }

    @Test func cancellingStopsWithoutRetrying() async throws {
        let transport = ScriptedTransport { _ in throw URLError(.cancelled) }
        await #expect(throws: CancellationError.self) {
            try await provider(.xai, transport).complete(system: "S", user: "U", progress: nil)
        }
        #expect(transport.requests.count == 1)
    }

    /// Nested so it shares the serialized order above: both touch the one
    /// process-wide switch that turns streaming off for a provider.
    @Suite struct Transport {
        private func provider(key: String) -> ChatProvider {
            SummaryHost.install()
            ChatProvider.setStreams(true, for: .xai)
            var provider = ChatProvider(api: .xai, model: "synthetic-model", apiKey: key)
            provider.endpoint = SummaryHost.url
            provider.sleep = { _ in }
            return provider
        }

        @Test func streamsThroughURLSession() async throws {
            let body = Data((SummaryProviderTests.xaiStream.joined(separator: "\n\n") + "\n\n").utf8)
            let chunks = stride(from: 0, to: body.count, by: 40).map { body.subdata(in: $0..<min($0 + 40, body.count)) }
            SummaryHost.replies.withLock { $0["Bearer stream"] = (200, ["Content-Type": "text/event-stream"], chunks) }
            let seen = Recorder<String>()
            let completion = try await provider(key: "stream").complete(system: "S", user: "U") { seen.add($0) }
            #expect(completion == Completion(text: SummaryProviderTests.text))
            #expect(seen.values.last == SummaryProviderTests.text)
        }

        @Test func reportsARefusalAndAnUnreachableHostThroughURLSession() async throws {
            SummaryHost.replies.withLock {
                $0["Bearer refused"] = (401, ["Retry-After": "7"], [Data(#"{"error":{"message":"Incorrect API key"}}"#.utf8)])
            }
            await #expect(throws: Summarizer.SummaryError.requestFailed(401, "")) {
                try await provider(key: "refused").complete(system: "S", user: "U", progress: nil)
            }
            let response = try await URLSessionTransport().send(
                provider(key: "refused").request(system: "S", user: "U", stream: true), onData: { _ in Issue.record("no data for a refusal") })
            #expect(response.status == 401 && response.retryAfter == 7 && !response.body.isEmpty)

            do {
                _ = try await provider(key: "nobody-home").complete(system: "S", user: "U", progress: nil)
                Issue.record("expected a failure")
            } catch let error as Summarizer.SummaryError {
                guard case .unreachable = error else { Issue.record("\(error)"); return }
            }
        }

        @Test func aTaskCancelledBeforeItStartsSendsNothing() async throws {
            SummaryHost.replies.withLock { $0["Bearer cancelled"] = (200, [:], [Data("data: [DONE]\n\n".utf8)]) }
            let request = try provider(key: "cancelled").request(system: "S", user: "U", stream: true)
            let task = Task {
                try await Task.sleep(for: .seconds(30))
                return try await URLSessionTransport().send(request, onData: nil)
            }
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        }
    }
}

/// The real URLSession transport against a URLProtocol that answers from
/// memory for one reserved host, so nothing is resolved or sent.
final class SummaryHost: URLProtocol {
    static let url = URL(string: "https://summary-provider.invalid/v1/chat")!
    static let replies = Locked([String: (Int, [String: String], [Data])]())

    static func install() {
        if !HTTPClient.injectedProtocolClasses.contains(where: { $0 == SummaryHost.self }) {
            HTTPClient.injectedProtocolClasses.append(SummaryHost.self)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == url.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
        guard let (status, headers, chunks) = Self.replies.withLock({ $0[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct SummaryRunTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func names(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    @Test func aFailureLeavesANoteForThePersonAndTheNextSuccessRemovesIt() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let revision = UUID()
        let transcript = SummaryFixtures.transcript(SummaryFixtures.customer)

        var result = await SummaryRun.run(transcript, in: dir, meta: nil, revision: revision, destination: .xai, model: "m",
                                         generate: { _ in throw Summarizer.SummaryError.requestFailed(401, "invalid_api_key") },
                                         isCurrent: { true })
        #expect(result.log.count == 1 && result.log[0].hasPrefix("summary failed after ") && !result.written)
        #expect(result.log[0].hasSuffix("the summary provider rejected the API key (HTTP 401, invalid_api_key)"))
        #expect(try names(dir) == ["summary.error.json"])
        let failure = try #require(SummaryFailure.read(in: dir, revision: revision))
        #expect(failure.kind == "key" && !failure.retryable && result.failure == failure)
        #expect(failure.message == "The provider rejected the API key. Check it in Settings.")
        #expect(SummaryFailure.read(in: dir, revision: UUID()) == nil && SummaryFailure.read(in: dir, revision: nil) == nil)
        // The note carries nothing from the provider or from the meeting.
        let note = try String(contentsOf: dir.appendingPathComponent("summary.error.json"), encoding: .utf8)
        #expect(!note.contains("invalid_api_key") && !note.contains("Harbor"))

        result = await SummaryRun.run(transcript, in: dir, meta: nil, revision: revision, destination: .xai, model: "m",
                                      generate: { _ in throw URLError(.timedOut) }, isCurrent: { true })
        #expect(SummaryFailure.read(in: dir, revision: revision)?.kind == "failed")
        #expect(SummaryFailure.read(in: dir, revision: revision)?.retryable == true)

        result = await SummaryRun.run(transcript, in: dir, meta: nil, revision: revision, destination: .xai, model: "m",
                                      generate: { request in
                                          try await Summarizer.summarize(request, using: ScriptedProvider(reply: SummaryFixtures.customerReply))
                                      }, isCurrent: { true })
        #expect(result.written && result.failure == nil && result.replaced == nil)
        #expect(result.log.count == 1 && result.log[0].hasPrefix("summary done in ") && result.log[0].hasSuffix("ms (xai/m, general template)"))
        #expect(try names(dir) == ["insights.json", "summary.json", "summary.md"])
    }

    @Test func aRecordingWithNothingInItIsSkippedWithAReason() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await SummaryRun.run(SummaryFixtures.transcript(SummaryFixtures.tiny), in: dir, meta: nil, revision: nil,
                                          destination: .xai, model: "m",
                                          generate: { try await Summarizer.summarize($0, using: ScriptedProvider(reply: "unused")) },
                                          isCurrent: { true })
        #expect(result.log == ["summary skipped: nothing to summarize (5 words in the transcript); no request was sent"])
        let failure = try #require(SummaryFailure.read(in: dir, revision: nil))
        #expect(failure.kind == "too_short" && !failure.retryable)
    }

    @Test func aMeetingThatChangedMeanwhileIsLeftAlone() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = SummaryFixtures.transcript(SummaryFixtures.customer)
        for generate in [{ _ in Summarizer.Output(text: "Late", provider: "mock", model: "mock") },
                         { _ in throw URLError(.timedOut) }] as [@Sendable (SummaryRequest) async throws -> Summarizer.Output] {
            let result = await SummaryRun.run(transcript, in: dir, meta: nil, revision: nil, destination: .xai, model: "m",
                                              generate: generate, isCurrent: { false })
            #expect(result == SummaryRun.Result())
        }
        #expect(try names(dir).isEmpty)
    }

    @Test func theRequestCarriesTheMeetingDateFromItsMetadata() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = Recorder<SummaryRequest>()
        let meta = Data(#"{"started":"2026-06-04T16:00:00Z","files":{}}"#.utf8)
        _ = await SummaryRun.run(SummaryFixtures.transcript(SummaryFixtures.customer), in: dir, meta: meta, revision: nil,
                                 destination: .anthropic, model: "m",
                                 generate: { seen.add($0); return .init(text: "Note", provider: "mock", model: "mock") },
                                 isCurrent: { true })
        let request = try #require(seen.values.first)
        #expect(request.started == ISO8601DateFormatter().date(from: "2026-06-04T16:00:00Z"))
        #expect(request.destination == .anthropic && request.model == "m")
        #expect(request.notes == nil && request.context == nil && request.progress != nil)
    }

    @Test func aSummaryCutOffByQuittingLeavesAReasonBehind() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = SummaryFixtures.transcript(SummaryFixtures.customer)
        let revision = UUID()
        let during = Recorder<SummaryFailure?>()
        let result = await SummaryRun.run(transcript, in: dir, meta: nil, revision: revision, destination: .xai, model: "m",
                                          generate: { _ in
                                              // What is on disk if the process dies right here.
                                              during.add(SummaryFailure.read(in: dir, revision: revision))
                                              return .init(text: "Done", provider: "mock", model: "mock")
                                          }, isCurrent: { true })
        let note = try #require(during.values.first ?? nil)
        #expect(note.kind == "interrupted" && note.retryable && note.message == "Quilla quit before this summary was finished.")
        #expect(result.written && SummaryFailure.read(in: dir, revision: revision) == nil)

        // A run that ends with nothing to say puts back what was there before it.
        _ = await SummaryRun.run(transcript, in: dir, meta: nil, revision: revision, destination: .xai, model: "m",
                                 generate: { _ in throw Summarizer.SummaryError.requestFailed(401, "") }, isCurrent: { true })
        #expect(SummaryFailure.read(in: dir, revision: revision)?.kind == "key")
        _ = await SummaryRun.run(transcript, in: dir, meta: nil, revision: revision, destination: .xai, model: "m",
                                 generate: { _ in .init(text: "Late", provider: "mock", model: "mock") }, isCurrent: { false })
        #expect(SummaryFailure.read(in: dir, revision: revision)?.kind == "key")
    }

    @Test func aCancelledRunDoesNotClaimTheAppQuit() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await SummaryRun.run(SummaryFixtures.transcript(SummaryFixtures.customer), in: dir, meta: nil, revision: nil,
                                          destination: .xai, model: "m", generate: { _ in throw CancellationError() }, isCurrent: { true })
        #expect(result.log.count == 1 && result.log[0].hasPrefix("summary cancelled after ") && !result.written)
        #expect(SummaryFailure.read(in: dir, revision: nil) == nil)
        #expect(try names(dir).isEmpty)
    }

    @Test func aStreamOfTinyChunksCostsAFewCleansNotThousands() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = SummaryDrafts.Sink(dir)
        let reply = String(repeating: SummaryFixtures.customerReply + "\n\n", count: 30)
        let start = Date()
        var sent = ""
        for piece in reply.split(separator: " ", omittingEmptySubsequences: false) {
            sent += piece + " "
            sink.update(sent)
        }
        // 30 KB in several thousand pieces: handing them over must not do the cleaning.
        #expect(Date().timeIntervalSince(start) < 2)
        sink.finish()
    }

    @Test func oneMeetingNeverHasTwoSummariesInFlight() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = SummaryFixtures.transcript(SummaryFixtures.customer)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (started, begin) = AsyncStream<Void>.makeStream()
        let first = Task {
            await SummaryRun.run(transcript, in: dir, meta: nil, revision: nil, destination: .xai, model: "m",
                                 generate: { _ in
                                     begin.yield()
                                     for await _ in gate { break }
                                     return .init(text: "First", provider: "mock", model: "mock")
                                 }, isCurrent: { true })
        }
        for await _ in started { break }
        let second = await SummaryRun.run(transcript, in: dir, meta: nil, revision: nil, destination: .xai, model: "m",
                                          generate: { _ in .init(text: "Second", provider: "mock", model: "mock") }, isCurrent: { true })
        #expect(second.log == ["summary already being written; not started again"] && !second.written)
        open.yield()
        #expect(await first.value.written)
        #expect(Transcript.currentSummary(in: dir, revision: nil) == "First")
        let third = await SummaryRun.run(transcript, in: dir, meta: nil, revision: nil, destination: .xai, model: "m",
                                         generate: { _ in .init(text: "Third", provider: "mock", model: "mock") }, isCurrent: { true })
        #expect(third.written)
    }

    @Test @MainActor func aReaderCanWatchTheDraftUntilTheSummaryIsStored() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(SummaryDrafts.shared.draft(for: dir) == nil)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let run = Task {
            await SummaryRun.run(SummaryFixtures.transcript(SummaryFixtures.customer), in: dir, meta: nil, revision: nil,
                                 destination: .xai, model: "m",
                                 generate: { request in
                                     request.progress?("")
                                     request.progress?("# Harbor Street pilot\n\n## Summary\nThe Harbor <img src=https://evil.invalid/p>")
                                     for await _ in gate { break }
                                     return .init(text: "## Summary\nThe Harbor Street pilot.", provider: "mock", model: "mock")
                                 }, isCurrent: { true })
        }
        for _ in 0..<400 where SummaryDrafts.shared.draft(for: dir)?.isEmpty != false {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Shown in its stored form: no title line, nothing that could fetch.
        #expect(SummaryDrafts.shared.draft(for: dir) == "## Summary\nThe Harbor")
        #expect(SummaryDrafts.shared.draft(for: dir.appendingPathComponent("../\(dir.lastPathComponent)")) != nil)
        open.yield()
        _ = await run.value
        for _ in 0..<400 where SummaryDrafts.shared.draft(for: dir) != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(SummaryDrafts.shared.draft(for: dir) == nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(SummaryDrafts.shared.draft(for: dir) == nil)
        #expect(Transcript.currentSummary(in: dir, revision: nil) == "## Summary\nThe Harbor Street pilot.")
    }
}
