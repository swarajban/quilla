import Foundation

enum AskEvent: Equatable, Sendable {
    case text(String)
    /// The provider finished the answer; `truncated` when it hit its length limit.
    case finished(truncated: Bool)
}

enum AskError: Error, Equatable, Sendable {
    case off
    case missingKey(SummaryDestination)
    case http(Int, String)
    /// An error the provider reported inside an open stream.
    case provider(String)
    /// The connection ended before the provider finished the answer.
    case interrupted
    case network(String)
    case empty

    /// Worth trying again without the user asking, while nothing has been shown yet.
    var transient: Bool {
        switch self {
        case .http(let status, _): status == 408 || status == 409 || status == 429 || status >= 500
        case .provider(let message): message.localizedCaseInsensitiveContains("overloaded")
        case .interrupted: true
        case .off, .missingKey, .network, .empty: false
        }
    }

    var message: String {
        switch self {
        case .off: "Summaries are turned off in Settings, so there is no provider to ask."
        case .missingKey(let provider): "Add your \(provider.askName) API key in Settings to ask questions."
        case .http(401, _), .http(403, _): "The provider rejected the API key. Check it in Settings."
        case .http(429, _): "The provider is rate limiting requests. Try again in a moment."
        case .http(let status, let detail) where status >= 500:
            "The provider is having trouble (HTTP \(status))." + (detail.isEmpty ? "" : " \(detail)")
        case .http(let status, let detail): "The request failed (HTTP \(status))." + (detail.isEmpty ? "" : " \(detail)")
        case .provider(let detail): "The provider stopped the answer." + (detail.isEmpty ? "" : " \(detail)")
        case .interrupted: "The connection dropped before the answer finished."
        case .network(let detail): detail.isEmpty ? "Couldn’t reach the provider." : detail
        case .empty: "The provider returned no answer."
        }
    }

    /// The readable part of a provider's error body, never more than a line or two.
    static func detail(_ body: Data) -> String {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let message = json?["message"] as? String ?? json?["error"] as? String
            ?? (json?["error"] as? [String: Any])?["message"] as? String
        let text = message ?? String(decoding: body.prefix(300), as: UTF8.self)
        return String(text.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(300))
    }
}

/// Turns the bytes of a provider's server-sent event stream into answer
/// text. Fed arbitrary chunks: a line, an event or a UTF-8 character may be
/// split anywhere. Each `data:` line is decoded on its own, so it does not
/// matter whether blank separator lines survive the transport.
struct AskDecoder: Sendable {
    let provider: SummaryDestination
    private var pending = Data()
    private var truncated = false
    private(set) var finished = false

    init(_ provider: SummaryDestination) { self.provider = provider }

    mutating func feed(_ chunk: Data) throws -> [AskEvent] {
        pending.append(chunk)
        var events = [AskEvent]()
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending = Data(pending[pending.index(after: newline)...])
            events += try decode(String(decoding: line, as: UTF8.self))
        }
        return events
    }

    /// The transport closed. A stream that never said it was done is an error,
    /// so a dropped connection is not mistaken for a complete answer.
    mutating func end() throws -> [AskEvent] {
        let rest = String(decoding: pending, as: UTF8.self)
        pending = Data()
        let events = try decode(rest)
        guard finished else { throw AskError.interrupted }
        return events
    }

    private mutating func decode(_ raw: String) throws -> [AskEvent] {
        guard !finished, raw.hasPrefix("data:") else { return [] }
        let payload = raw.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
        if payload == "[DONE]" { return finish() }
        guard let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return [] }
        if let error = json["error"] {
            let detail = (error as? [String: Any])?["message"] as? String ?? error as? String ?? ""
            throw AskError.provider(String(detail.prefix(300)))
        }
        return provider == .anthropic ? anthropic(json) : chat(json)
    }

    private mutating func finish() -> [AskEvent] {
        finished = true
        return [.finished(truncated: truncated)]
    }

    /// OpenAI-compatible chat completion chunks, as xAI sends them.
    private mutating func chat(_ json: [String: Any]) -> [AskEvent] {
        guard let choice = (json["choices"] as? [[String: Any]])?.first else { return [] }
        if choice["finish_reason"] as? String == "length" { truncated = true }
        guard let text = (choice["delta"] as? [String: Any])?["content"] as? String, !text.isEmpty else { return [] }
        return [.text(text)]
    }

    /// Anthropic Messages events. Thinking, tool and ping events carry no answer text.
    private mutating func anthropic(_ json: [String: Any]) -> [AskEvent] {
        switch json["type"] as? String {
        case "content_block_delta":
            guard let delta = json["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String, !text.isEmpty else { return [] }
            return [.text(text)]
        case "message_delta":
            if (json["delta"] as? [String: Any])?["stop_reason"] as? String == "max_tokens" { truncated = true }
            return []
        case "message_stop":
            return finish()
        default:
            return []
        }
    }
}
