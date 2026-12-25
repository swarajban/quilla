import Foundation
import Synchronization

/// A value several tasks share behind a lock.
final class Locked<Value: Sendable>: Sendable {
    private let value: Mutex<Value>

    init(_ value: Value) {
        self.value = Mutex(value)
    }

    func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
        value.withLock { body(&$0) }
    }
}

/// What a provider wrote, and whether it stopped because it ran out of
/// output tokens rather than because it was done.
struct Completion: Sendable, Equatable {
    var text: String
    var truncated = false
}

/// A chat-model client.
protocol TextCompleting: Sendable {
    /// `progress` receives everything written so far each time more arrives,
    /// and an empty string when a failed attempt is being started over.
    func complete(system: String, user: String, progress: (@Sendable (String) -> Void)?) async throws -> Completion
}

struct ChatResponse: Sendable {
    var status: Int
    var retryAfter: Double?
    var body = Data()
}

/// The network under a provider, so everything above it can be tested with
/// no network at all.
protocol ChatTransport: Sendable {
    /// Send one request. `onData` receives a successful body as it arrives.
    func send(_ request: URLRequest, onData: (@Sendable (Data) -> Void)?) async throws -> ChatResponse
}

/// xAI (OpenAI-compatible chat completions) and Anthropic (Messages API)
/// behind one client. The reply is streamed, so a long summary shows up as it
/// is written and a stalled connection is noticed; transient failures are
/// retried with a pause; and anything else comes back as an error a person
/// can act on.
struct ChatProvider: TextCompleting {
    enum API: String, Sendable {
        case xai, anthropic

        var endpoint: URL {
            switch self {
            case .xai: URL(string: "https://api.x.ai/v1/chat/completions")!
            case .anthropic: URL(string: "https://api.anthropic.com/v1/messages")!
            }
        }
    }

    let api: API
    let model: String
    let apiKey: String
    var endpoint: URL?
    var transport: any ChatTransport = URLSessionTransport()
    var sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var attempts = 3
    var maxTokens = 8192

    /// A provider whose stream could not be read is asked for whole replies
    /// for the rest of this run, so one surprise costs one extra request.
    private static let wholeReplies = Locked(Set<String>())

    static func streams(_ api: API) -> Bool {
        !wholeReplies.withLock { $0.contains(api.rawValue) }
    }

    static func setStreams(_ streams: Bool, for api: API) {
        wholeReplies.withLock { if streams { $0.remove(api.rawValue) } else { $0.insert(api.rawValue) } }
    }

    func complete(system: String, user: String, progress: (@Sendable (String) -> Void)?) async throws -> Completion {
        var attempt = 1
        var stream = Self.streams(api), unread = false
        while true {
            do {
                let completion = try await once(system: system, user: user, stream: stream, progress: progress)
                // Only a provider that answers whole but not streamed has a
                // stream this build cannot read. A page that was never the
                // provider (a captive portal) fails both ways and proves nothing.
                if unread { Self.setStreams(false, for: api) }
                return completion
            } catch is UnreadableStream {
                stream = false
                unread = true
                progress?("")
            } catch let failure as Failure where failure.retry && attempt < attempts {
                progress?("")
                let asked = failure.retryAfter.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
                try await sleep(min(max(attempt == 1 ? 2 : 8, asked), 30))
                attempt += 1
            } catch let failure as Failure {
                throw failure.error
            }
        }
    }

    // MARK: - One request

    private struct UnreadableStream: Error {}

    private struct Failure: Error {
        var error: Summarizer.SummaryError
        var retryAfter: Double?
        /// Worth another attempt after a pause: the network, a busy provider
        /// or a rate limit. A refusal, or an account out of credit, is not.
        var retry = false

        init(_ error: Summarizer.SummaryError, retry: Bool = false, retryAfter: Double? = nil) {
            self.error = error
            self.retry = retry
            self.retryAfter = retryAfter
        }

        /// What a refusal means, judged from the provider's message. The
        /// message itself goes no further than this: only its error code is
        /// kept, because a message can quote the request.
        init(status: Int, body: Data, retryAfter: Double?) {
            let (code, message) = StreamReader.error(body)
            let text = message.lowercased()
            let tooLong = status == 413 || status == 400 && ["context", "too long", "too large", "too many tokens",
                                                             "maximum prompt", "prompt length"].contains { text.contains($0) }
            let credit = ["credit", "quota", "billing", "balance", "payment"].contains { text.contains($0) }
            self.init(.requestFailed(tooLong ? 413 : status, code),
                      retry: [408, 425, 500, 502, 503, 504, 529].contains(status) || status == 429 && !credit,
                      retryAfter: retryAfter)
        }
    }

    func request(system: String, user: String, stream: Bool) throws -> URLRequest {
        var request = URLRequest(url: endpoint ?? api.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": model, "max_tokens": maxTokens]
        switch api {
        case .xai:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            body["messages"] = [["role": "system", "content": system], ["role": "user", "content": user]]
        case .anthropic:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body["system"] = system
            body["messages"] = [["role": "user", "content": user]]
        }
        if stream {
            body["stream"] = true
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    private func once(system: String, user: String, stream: Bool,
                      progress: (@Sendable (String) -> Void)?) async throws -> Completion {
        let request = try request(system: system, user: user, stream: stream)
        let reader = Locked(StreamReader(api: api))
        let response: ChatResponse
        let onData: @Sendable (Data) -> Void = { data in
            let text = reader.withLock { $0.read(data) ? $0.completion.text : String?.none }
            if let text { progress?(text) }
        }
        do {
            response = try await transport.send(request, onData: stream ? onData : nil)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            // A request that sat silent for the whole timeout is not asked
            // again: the queue behind this meeting should not wait three times.
            throw Failure(.unreachable(error.localizedDescription), retry: error.code != .timedOut)
        }
        guard response.status == 200 else {
            throw Failure(status: response.status, body: response.body, retryAfter: response.retryAfter)
        }
        if stream {
            let read = reader.withLock { state -> StreamReader in
                _ = state.read(Data("\n".utf8))
                return state
            }
            let completion = read.completion
            if let failure = read.failure { throw Failure(status: failure.status, body: failure.body, retryAfter: nil) }
            if read.events > 0 {
                // A stream that just stops, with no sign-off from the
                // provider, may be half a summary. Ask for a whole reply.
                guard read.finished else { throw UnreadableStream() }
                guard !completion.text.isEmpty else { throw Failure(completion.truncated ? .outOfTokens : .emptyResponse) }
                return completion
            }
            // No events at all: either the provider ignored "stream" and sent
            // a whole reply, or it speaks a dialect this build cannot read.
        }
        guard let completion = StreamReader.whole(response.body, api: api) else {
            if stream { throw UnreadableStream() }
            throw Failure(.emptyResponse)
        }
        guard !completion.text.isEmpty else { throw Failure(completion.truncated ? .outOfTokens : .emptyResponse) }
        progress?(completion.text)
        return completion
    }
}

/// Turns the bytes of a server-sent event stream into the text written so far.
struct StreamReader: Sendable {
    let api: ChatProvider.API
    private(set) var completion = Completion(text: "")
    private(set) var events = 0
    /// Whether the provider said the reply was complete (or cut off).
    private(set) var finished = false
    /// An error the provider sent in place of the rest of the stream.
    private(set) var failure: (status: Int, body: Data)?
    private var pending = Data()

    init(api: ChatProvider.API) {
        self.api = api
    }

    /// Take in more bytes. Returns whether the text grew.
    mutating func read(_ data: Data) -> Bool {
        pending.append(data)
        let before = completion.text.utf8.count
        while let newline = pending.firstIndex(of: 0x0A) {
            var line = pending[pending.startIndex..<newline]
            pending = pending[pending.index(after: newline)...]
            if line.last == 0x0D { line = line.dropLast() }
            guard line.starts(with: Data("data:".utf8)) else { continue }
            let payload = Data(line.dropFirst(5).drop { $0 == 0x20 })
            if payload == Data("[DONE]".utf8) {
                finished = true
                continue
            }
            guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
            events += 1
            event(json)
        }
        pending = Data(pending)
        return completion.text.utf8.count > before
    }

    private mutating func event(_ json: [String: Any]) {
        if let error = json["error"], !(error is NSNull) {
            let type = (error as? [String: Any])?["type"] as? String ?? ""
            let status = type.contains("overloaded") ? 529 : type.contains("rate_limit") ? 429
                : type.contains("invalid") || type.contains("authentication") || type.contains("permission") ? 400 : 500
            failure = (status, (try? JSONSerialization.data(withJSONObject: ["error": error])) ?? Data())
            return
        }
        switch api {
        case .xai:
            guard let choice = (json["choices"] as? [[String: Any]])?.first else { return }
            if let text = (choice["delta"] as? [String: Any])?["content"] as? String { completion.text += text }
            if let reason = choice["finish_reason"] as? String {
                finished = true
                if reason == "length" { completion.truncated = true }
            }
        case .anthropic:
            let delta = json["delta"] as? [String: Any]
            switch json["type"] as? String {
            case "content_block_delta":
                if delta?["type"] as? String == "text_delta", let text = delta?["text"] as? String { completion.text += text }
            case "message_delta":
                if let reason = delta?["stop_reason"] as? String {
                    finished = true
                    if reason == "max_tokens" { completion.truncated = true }
                }
            case "message_stop": finished = true
            default: break
            }
        }
    }

    /// The provider's error code and message from an error body. The code is
    /// kept only when it is an identifier, never a sentence.
    static func error(_ body: Data) -> (code: String, message: String) {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return ("", String(decoding: body.prefix(2_000), as: UTF8.self))
        }
        let error = json["error"] as? [String: Any]
        let codes = [error?["code"], error?["type"], json["code"], json["type"]].compactMap { $0 as? String }
        let code = codes.first { $0 != "error" && $0.range(of: "^[A-Za-z0-9_.-]{1,60}$", options: .regularExpression) != nil }
        let message = error?["message"] as? String ?? json["error"] as? String ?? json["message"] as? String ?? ""
        return (code ?? "", message)
    }

    /// A reply that arrived whole, as both providers send without "stream".
    static func whole(_ body: Data, api: ChatProvider.API) -> Completion? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        switch api {
        case .xai:
            guard let choice = (json["choices"] as? [[String: Any]])?.first,
                  let message = choice["message"] as? [String: Any] else { return nil }
            return Completion(text: message["content"] as? String ?? "",
                              truncated: choice["finish_reason"] as? String == "length")
        case .anthropic:
            guard let content = json["content"] as? [[String: Any]] else { return nil }
            let text = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            return Completion(text: text, truncated: json["stop_reason"] as? String == "max_tokens")
        }
    }
}

/// URLSession with a delegate, which delivers a body as it arrives on every
/// platform Foundation runs on.
struct URLSessionTransport: ChatTransport {
    func send(_ request: URLRequest, onData: (@Sendable (Data) -> Void)?) async throws -> ChatResponse {
        try Task.checkCancellation()
        let receiver = Receiver(onData: onData)
        let session = URLSession(configuration: HTTPClient.session().configuration, delegate: receiver, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class Receiver: NSObject, URLSessionDataDelegate, Sendable {
        private struct State: Sendable {
            var response = ChatResponse(status: -1)
            var continuation: CheckedContinuation<ChatResponse, Error>?
            /// The outcome, kept when it arrives before anyone is waiting.
            var outcome: Result<ChatResponse, any Error>?
        }

        private struct Waiting: Sendable {
            var continuation: CheckedContinuation<ChatResponse, Error>?
            var outcome: Result<ChatResponse, any Error>
            var pair: (CheckedContinuation<ChatResponse, Error>?, Result<ChatResponse, any Error>) { (continuation, outcome) }
        }

        private let state = Locked(State())
        private let onData: (@Sendable (Data) -> Void)?

        init(onData: (@Sendable (Data) -> Void)?) {
            self.onData = onData
        }

        func start(_ continuation: CheckedContinuation<ChatResponse, Error>) {
            let outcome = state.withLock { state -> Result<ChatResponse, any Error>? in
                if state.outcome == nil { state.continuation = continuation }
                return state.outcome
            }
            if let outcome { continuation.resume(with: outcome) }
        }

        /// A provider that answers with a redirect is not followed: the
        /// meeting's text goes to the host it was addressed to or nowhere.
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let status = (dataTask.response as? HTTPURLResponse)?.statusCode
            state.withLock { $0.response.body.append(data) }
            if status == 200 { onData?(data) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let http = task.response as? HTTPURLResponse
            let (continuation, outcome) = state.withLock { state -> Waiting in
                if let http {
                    state.response.status = http.statusCode
                    state.response.retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                }
                let outcome: Result<ChatResponse, any Error>
                if let error {
                    outcome = .failure(error)
                } else if state.response.status < 0 {
                    outcome = .failure(URLError(.badServerResponse))
                } else {
                    outcome = .success(state.response)
                }
                let waiting = Waiting(continuation: state.continuation, outcome: outcome)
                state.continuation = nil
                state.outcome = outcome
                return waiting
            }.pair
            continuation?.resume(with: outcome)
        }
    }
}
