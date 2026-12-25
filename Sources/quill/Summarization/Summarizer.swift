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
        /// Whether the provider ran out of output tokens before it finished.
        var truncated = false

        init(text: String, provider: String, model: String, title: String? = nil,
             template: String? = nil, parts: Int = 1, notes: Bool = false, truncated: Bool = false) {
            self.truncated = truncated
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
        case unreachable(String)
        case outOfTokens

        var description: String {
            switch self {
            case .missingKey(let provider):
                return "no API key for \(provider) — add \"api_keys\": {\"\(provider)\": \"...\"} to ~/.config/quill/config.json or export \(provider.uppercased())_API_KEY"
            case .unsupportedProvider(let p): return "unknown summary provider \"\(p)\""
            case .requestFailed(let s, let code):
                // Only the status and the provider's own error code are ever
                // printed: an error message can quote the request back.
                let detail = code.isEmpty ? "HTTP \(s)" : "HTTP \(s), \(code)"
                switch s {
                case 401, 403: return "the summary provider rejected the API key (\(detail))"
                case 404: return "the summary provider does not know this model (\(detail)); check summary.model"
                case 413: return "the meeting is too long for the summary provider (\(detail))"
                case 429: return "the summary provider is rate limiting this key or the account is out of credit (\(detail))"
                case 500...599: return "the summary provider had a problem (\(detail))"
                default: return "summary request failed (\(detail))"
                }
            case .emptyResponse: return "summary provider returned no text"
            case .unreachable(let reason): return "couldn't reach the summary provider: \(reason)"
            case .outOfTokens: return "the summary provider ran out of output tokens before writing anything"
            case .tooShort(let words):
                return "nothing to summarize (\(words) word\(words == 1 ? "" : "s") in the transcript); no request was sent"
            }
        }

        /// A sentence for the person, where the log line would not help them.
        var advice: String {
            switch self {
            case .missingKey(let provider): return "No API key for \(provider == "xai" ? "xAI" : provider.capitalized). Add one in Settings."
            case .requestFailed(401, _), .requestFailed(403, _): return "The provider rejected the API key. Check it in Settings."
            case .requestFailed(404, _): return "The provider does not know this model. Check the model in Settings."
            case .requestFailed(413, _): return "This meeting is too long for the provider to summarize."
            case .requestFailed(429, _): return "The provider is rate limiting this key, or the account is out of credit."
            case .requestFailed(500...599, _): return "The provider had a problem. Try again in a few minutes."
            case .unreachable: return "Couldn’t reach the provider. Check the connection and try again."
            case .outOfTokens, .emptyResponse: return "The provider returned nothing. Try again, or try another model."
            case .tooShort: return "There was too little in this recording to summarize."
            case .unsupportedProvider, .requestFailed: return "The summary request failed. See transcribe.log in the meeting folder."
            }
        }

        /// The provider refused the request for its size, so reading the
        /// meeting in smaller parts can still succeed.
        var isTooLong: Bool {
            if case .requestFailed(413, _) = self { return true }
            return false
        }
    }

    /// Appended to a summary the provider did not finish, so a list that
    /// stops mid-way is never mistaken for the whole of it.
    static let cutShort = "(Summary cut short: the provider reached its output limit.)"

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

        guard let api = ChatProvider.API(rawValue: providerName) else {
            throw SummaryError.unsupportedProvider(providerName)
        }
        return try await summarize(request, using: ChatProvider(api: api, model: request.model, apiKey: key))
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

        let custom = request.customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        // The person watching sees the summary in its stored form as it is
        // written: sanitized, and without the title line.
        let draft = request.progress.map { progress in
            { @Sendable (text: String) in progress(SummaryMarkdown.clean(text, titled: !custom).body) }
        }
        var budget = budget
        while true {
            let parts = SummaryPrompt.parts(turns, budget: budget)
            do {
                let reply: Completion
                if parts.count <= 1 {
                    reply = try await provider.complete(
                        system: SummaryPrompt.system(request), user: SummaryPrompt.user(request, turns: turns),
                        progress: draft)
                } else {
                    var notes = [String]()
                    for index in parts.indices {
                        let user = SummaryPrompt.partUser(request, parts: parts, index: index, all: turns)
                        let written = try await provider.complete(
                            system: SummaryPrompt.partSystem(
                                part: index + 1, of: parts.count, notes: user.contains("<my_notes>")),
                            user: user, progress: nil)
                        notes.append(SummaryMarkdown.clean(written.text, titled: false).body)
                    }
                    reply = try await provider.complete(
                        system: SummaryPrompt.system(request, parts: true),
                        user: SummaryPrompt.combineUser(request, parts: parts, notes: notes, all: turns),
                        progress: draft)
                }
                let cleaned = SummaryMarkdown.clean(reply.text, titled: !custom)
                guard !cleaned.body.isEmpty else { throw SummaryError.emptyResponse }
                return Output(text: cleaned.body + (reply.truncated ? "\n\n" + cutShort : ""), provider: request.destination.rawValue, model: request.model,
                              title: cleaned.title, template: custom ? nil : request.template.id,
                              parts: max(parts.count, 1), notes: SummaryPrompt.hasNotes(request),
                              truncated: reply.truncated)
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
    var truncated: Bool?

    static func write(_ output: Summarizer.Output, to dir: URL, revision: UUID?) throws {
        let doc = SummaryDocument(
            provider: output.provider,
            model: output.model,
            created_at: ISO8601DateFormatter().string(from: Date()),
            summary: output.text, recordingRevision: revision,
            template: output.template, parts: output.parts > 1 ? output.parts : nil,
            notes: output.notes ? true : nil, truncated: output.truncated ? true : nil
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

    /// Keep the current summary before a new one replaces it at the person's
    /// request: summary.md, summary.json and insights.json become
    /// `.previous` files, and a `.previous` already there is kept under the
    /// time it was set aside, so no summary is ever lost. Returns the text
    /// that was current.
    static func archive(in dir: URL, now: Date = Date()) -> String? {
        let fm = FileManager.default
        let current = try? String(contentsOf: dir.appendingPathComponent("summary.md"), encoding: .utf8)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = format.string(from: now)
        for name in ["summary.md", "summary.json", MeetingInsights.file] {
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            let file = dir.appendingPathComponent(name)
            let previous = dir.appendingPathComponent("\(stem).previous.\(ext)")
            guard current != nil else { continue }
            if fm.fileExists(atPath: previous.path) {
                var older = dir.appendingPathComponent("\(stem).previous-\(stamp).\(ext)")
                var count = 2
                while fm.fileExists(atPath: older.path) {
                    older = dir.appendingPathComponent("\(stem).previous-\(stamp)-\(count).\(ext)")
                    count += 1
                }
                try? fm.moveItem(at: previous, to: older)
            }
            if fm.fileExists(atPath: file.path) { try? fm.copyItem(at: file, to: previous) }
        }
        return current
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
