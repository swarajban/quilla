import Foundation

/// Post-recording LLM summarization. The meeting's speaker-tagged text goes
/// to a chat model, xAI by default (grok-4.5) or Anthropic as the alternative
/// (claude-sonnet-5), and the reply lands in the session folder as summary.md
/// plus a machine-readable summary.json and insights.json. Pure URLSession,
/// no new dependencies; nothing is uploaded beyond the transcript text and,
/// when the user took any, their notes.
enum Summarizer {
    struct Output: Sendable {
        let text: String
        let provider: String
        let model: String
        /// A short title the provider gave the meeting, when it gave one.
        var title: String?
        var template: String?
        /// How many parts a long meeting was read in. 1 for a single pass.
        var parts = 1
        /// Whether the user's own notes shaped this summary.
        var notes = false

        init(text: String, provider: String, model: String, title: String? = nil,
             template: String? = nil, parts: Int = 1, notes: Bool = false) {
            self.text = text
            self.provider = provider
            self.model = model
            self.title = title
            self.template = template
            self.parts = parts
            self.notes = notes
        }
    }

    enum SummaryError: Error, CustomStringConvertible, Equatable {
        case missingKey(String)
        case unsupportedProvider(String)
        case requestFailed(Int, String)
        case emptyResponse
        case tooShort(words: Int)

        var description: String {
            switch self {
            case .missingKey(let provider):
                return "no API key for \(provider) — add \"api_keys\": {\"\(provider)\": \"...\"} to ~/.config/quill/config.json or export \(provider.uppercased())_API_KEY"
            case .unsupportedProvider(let p): return "unknown summary provider \"\(p)\""
            case .requestFailed(let s, let body):
                return "summary request failed (HTTP \(s)): \(body)"
            case .emptyResponse: return "summary provider returned no text"
            case .tooShort(let words):
                return "nothing to summarize (\(words) word\(words == 1 ? "" : "s") in the transcript); no request was sent"
            }
        }

        /// The provider refused the request for its size, so reading the
        /// meeting in smaller parts can still succeed.
        var isTooLong: Bool {
            guard case .requestFailed(let status, let body) = self, status == 400 || status == 413 else { return false }
            let text = body.lowercased()
            return status == 413 || ["context", "too long", "too large", "too many tokens", "maximum prompt", "prompt length"]
                .contains { text.contains($0) }
        }
    }

    /// Supplies calendar context for a meeting folder. Unset by default, so
    /// nothing beyond the transcript and the user's notes is sent unless a
    /// caller that holds the user's consent installs this.
    nonisolated(unsafe) static var context: (@Sendable (URL) -> SummaryContext?)?

    /// Summarize a meeting with the provider pinned for it. Pure: the caller
    /// writes the result to disk.
    static func summarize(_ request: SummaryRequest) async throws -> Output {
        let providerName = request.destination.rawValue
        guard request.destination != .disabled else { throw SummaryError.unsupportedProvider(providerName) }
        guard let key = Config.apiKey(providerName) else {
            throw SummaryError.missingKey(providerName)
        }

        let provider: TextCompleting
        switch providerName {
        case "xai":
            provider = XAICompleter(model: request.model, apiKey: key)
        case "anthropic":
            provider = AnthropicCompleter(model: request.model, apiKey: key)
        default:
            throw SummaryError.unsupportedProvider(providerName)
        }
        return try await summarize(request, using: provider)
    }

    /// The whole summary pipeline against any provider: one request for a
    /// meeting that fits, otherwise working notes on each part and one
    /// request to combine them. A meeting with next to nothing in it costs
    /// no request at all.
    static func summarize(_ request: SummaryRequest, using provider: TextCompleting,
                          budget: Int = SummaryPrompt.passBudget) async throws -> Output {
        let turns = SummaryPrompt.turns(request.transcript.segments)
        let words = turns.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        let characters = turns.reduce(0) { $0 + $1.text.count }
        guard words >= 12 || characters >= 80 else { throw SummaryError.tooShort(words: words) }

        var budget = budget
        while true {
            let parts = SummaryPrompt.parts(turns, budget: budget)
            do {
                let reply: String
                if parts.count <= 1 {
                    reply = try await provider.complete(
                        system: SummaryPrompt.system(request), user: SummaryPrompt.user(request, turns: turns))
                } else {
                    var notes = [String]()
                    for index in parts.indices {
                        let user = SummaryPrompt.partUser(request, parts: parts, index: index, all: turns)
                        let written = try await provider.complete(
                            system: SummaryPrompt.partSystem(
                                part: index + 1, of: parts.count, notes: user.contains("<my_notes>")),
                            user: user)
                        notes.append(SummaryMarkdown.clean(written, titled: false).body)
                    }
                    reply = try await provider.complete(
                        system: SummaryPrompt.system(request, parts: true),
                        user: SummaryPrompt.combineUser(request, parts: parts, notes: notes, all: turns))
                }
                let custom = request.customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                let cleaned = SummaryMarkdown.clean(reply, titled: !custom)
                guard !cleaned.body.isEmpty else { throw SummaryError.emptyResponse }
                return Output(text: cleaned.body, provider: request.destination.rawValue, model: request.model,
                              title: cleaned.title, template: custom ? nil : request.template.id,
                              parts: max(parts.count, 1), notes: SummaryPrompt.hasNotes(request))
            } catch let error as SummaryError where error.isTooLong && parts.count < 16 && budget > 2_000 {
                let largest = parts.map { $0.reduce(0) { $0 + SummaryPrompt.tokens($1.line) + 1 } }.max() ?? budget
                budget = min(budget, largest) / 2
            }
        }
    }

    static func sanitize(_ text: String) -> String {
        SummaryMarkdown.sanitize(text)
    }
}

/// A chat-model client. Both implementations are plain structs carrying
/// model + key, so they're Sendable and stateless.
protocol TextCompleting: Sendable {
    func complete(system: String, user: String) async throws -> String
}

// MARK: - xAI (OpenAI-compatible chat completions)

struct XAICompleter: TextCompleting {
    let model: String
    let apiKey: String

    func complete(system: String, user: String) async throws -> String {
        let url = URL(string: "https://api.x.ai/v1/chat/completions")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 8192,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await send(request)
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = json["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any],
            let text = message["content"] as? String,
            !text.isEmpty
        else { throw Summarizer.SummaryError.emptyResponse }
        return text
    }

    func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await HTTPClient.session().data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Summarizer.SummaryError.requestFailed(-1, "no HTTP response")
        }
        guard http.statusCode == 200 else {
            throw Summarizer.SummaryError.requestFailed(http.statusCode, errorBody(data))
        }
        return data
    }
}

// MARK: - Anthropic (Messages API)

struct AnthropicCompleter: TextCompleting {
    let model: String
    let apiKey: String

    func complete(system: String, user: String) async throws -> String {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 8192,
            "system": system,
            "messages": [
                ["role": "user", "content": user],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await send(request)
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let content = json["content"] as? [[String: Any]],
            let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String,
            !text.isEmpty
        else { throw Summarizer.SummaryError.emptyResponse }
        return text
    }

    func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await HTTPClient.session().data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Summarizer.SummaryError.requestFailed(-1, "no HTTP response")
        }
        guard http.statusCode == 200 else {
            throw Summarizer.SummaryError.requestFailed(http.statusCode, errorBody(data))
        }
        return data
    }
}

/// Best-effort extraction of a provider's error message from a non-2xx body.
private func errorBody(_ data: Data) -> String {
    if
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let message = json["message"] as? String
            ?? (json["error"] as? String)
            ?? (json["error"] as? [String: Any])?["message"] as? String
    {
        return message
    }
    let raw = String(data: data, encoding: .utf8) ?? ""
    return String(raw.prefix(300))
}

/// Canonical summary artifact. summary.json records provenance (provider,
/// model, template); summary.md is the same text rendered for reading. Both
/// writes are atomic so a partial summary never exists on disk.
struct SummaryDocument: Codable {
    let provider: String
    let model: String
    let created_at: String
    let summary: String
    var recordingRevision: UUID?
    var template: String?
    var parts: Int?
    var notes: Bool?

    static func write(_ output: Summarizer.Output, to dir: URL, revision: UUID?) throws {
        let doc = SummaryDocument(
            provider: output.provider,
            model: output.model,
            created_at: ISO8601DateFormatter().string(from: Date()),
            summary: output.text, recordingRevision: revision,
            template: output.template, parts: output.parts > 1 ? output.parts : nil,
            notes: output.notes ? true : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(doc)
            .write(to: dir.appendingPathComponent("summary.json"), options: .atomic)
        try Data(output.text.utf8)
            .write(to: dir.appendingPathComponent("summary.md"), options: .atomic)
        // The insights describe this summary and only this one. They are a
        // convenience on top of it, so failing to write them is not a failed
        // summary, but stale ones must not outlive the summary they describe.
        var insights = MeetingInsights(title: output.title, markdown: output.text)
        let url = dir.appendingPathComponent(MeetingInsights.file)
        if insights.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            insights.template = output.template
            insights.provider = output.provider
            insights.model = output.model
            insights.created_at = doc.created_at
            insights.recordingRevision = revision
            do { try insights.write(to: dir) } catch { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Move the summary of an earlier revision aside, with its insights, and
    /// return its text so a notes mirror that still matches can be updated.
    static func retire(in dir: URL) -> (summary: String?, failures: [String]) {
        let fm = FileManager.default
        let prior = (try? Data(contentsOf: dir.appendingPathComponent("summary.json")))
            .flatMap { try? JSONDecoder().decode(SummaryDocument.self, from: $0) }
        var failures = [String]()
        for name in ["summary.json", "summary.md", MeetingInsights.file] {
            let file = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: file.path) else { continue }
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            do {
                try Data(contentsOf: file).write(to: dir.appendingPathComponent("\(stem).previous.\(ext)"), options: .atomic)
                try fm.removeItem(at: file)
            } catch {
                failures.append("couldn't archive prior \(name): \(error)")
            }
        }
        return (prior?.summary, failures)
    }
}
