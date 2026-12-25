import Foundation

/// insights.json: what the app can use from a summary without reading
/// Markdown, namely a short title and the action items. It is derived from
/// the summary that was just written and nothing else, so it costs no extra
/// provider call and can never say more than the summary does. Written next
/// to summary.md for a new summary; an older meeting has none until the user
/// regenerates its summary.
struct MeetingInsights: Codable, Equatable, Sendable {
    struct ActionItem: Codable, Equatable, Sendable {
        var text: String
        /// The speaker name as the summary gives it, or "You".
        var owner: String?
        /// True when the owner is the person who recorded the meeting.
        var mine: Bool
        /// The date in the words used in the meeting ("Friday").
        var due: String?
    }

    static let file = "insights.json"

    var version = 1
    var title: String?
    /// The one or two sentence gist under "Summary".
    var gist: String?
    var action_items = [ActionItem]()
    var decisions = [String]()
    var open_questions = [String]()
    /// The headings of the remaining sections, in order.
    var topics = [String]()
    var template: String?
    var provider: String?
    var model: String?
    var created_at: String?
    var recordingRevision: UUID?

    var isEmpty: Bool {
        title == nil && gist == nil && action_items.isEmpty && decisions.isEmpty && open_questions.isEmpty && topics.isEmpty
    }

    private enum Section { case gist, decisions, actions, questions, topic }

    /// Read the structure out of a summary's Markdown. Lenient about how a
    /// provider words its headings and bullets; anything it cannot place is
    /// left in the summary and out of the insights.
    init(title: String? = nil, markdown: String) {
        self.title = title
        var section: Section?
        var gist = [String]()
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            if let heading = SummaryMarkdown.heading(line) {
                section = Self.section(heading.text)
                if section == .topic, heading.level <= 2 { topics.append(heading.text) }
                continue
            }
            // "**Action items**" on a line of its own, where a heading was asked for.
            if let bold = SummaryMarkdown.boldLine(line), Self.section(bold) != .topic {
                section = Self.section(bold)
                continue
            }
            guard let section else { continue }
            let bullet = SummaryMarkdown.bullet(line)
            switch section {
            case .gist: if gist.count < 4 { gist.append(Self.plain(bullet ?? line.trimmingCharacters(in: .whitespaces))) }
            case .decisions: if let bullet { decisions.append(Self.plain(bullet)) }
            case .questions: if let bullet { open_questions.append(Self.plain(bullet)) }
            case .actions: if let bullet, let item = Self.action(bullet) { action_items.append(item) }
            case .topic: break
            }
        }
        let joined = gist.filter { !$0.isEmpty }.joined(separator: " ")
        self.gist = joined.isEmpty ? nil : joined
    }

    static func read(in dir: URL) -> Self? {
        let url = dir.appendingPathComponent(file)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= 1_000_000,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: dir.appendingPathComponent(Self.file), options: .atomic)
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        title = try values.decodeIfPresent(String.self, forKey: .title)
        gist = try values.decodeIfPresent(String.self, forKey: .gist)
        action_items = try values.decodeIfPresent([ActionItem].self, forKey: .action_items) ?? []
        decisions = try values.decodeIfPresent([String].self, forKey: .decisions) ?? []
        open_questions = try values.decodeIfPresent([String].self, forKey: .open_questions) ?? []
        topics = try values.decodeIfPresent([String].self, forKey: .topics) ?? []
        template = try values.decodeIfPresent(String.self, forKey: .template)
        provider = try values.decodeIfPresent(String.self, forKey: .provider)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        created_at = try values.decodeIfPresent(String.self, forKey: .created_at)
        recordingRevision = try values.decodeIfPresent(UUID.self, forKey: .recordingRevision)
    }

    // MARK: - Parsing

    private static func section(_ heading: String) -> Section {
        let name = heading.lowercased().filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces)
        switch name {
        case "summary", "tldr", "overview", "gist": return .gist
        case "decisions", "decisions made", "key decisions": return .decisions
        case "action items", "actions", "next steps", "todos", "to dos", "followups", "follow ups", "action items and next steps":
            return .actions
        case "open questions", "questions", "unresolved questions", "open issues": return .questions
        default: return .topic
        }
    }

    /// One action item from the text of its bullet:
    /// `**Owner**: what they will do (due Friday)`, with the owner and the
    /// date both optional and a task-list box tolerated.
    static func action(_ bullet: String) -> ActionItem? {
        var text = bullet
        for box in ["[ ] ", "[x] ", "[X] "] where text.hasPrefix(box) { text = String(text.dropFirst(box.count)) }
        var owner: String?
        if text.hasPrefix("**"), let close = text.dropFirst(2).range(of: "**") {
            var name = String(text[text.index(text.startIndex, offsetBy: 2)..<close.lowerBound])
            var rest = text[close.upperBound...].trimmingCharacters(in: .whitespaces)
            let colon = name.hasSuffix(":")
            if colon { name.removeLast() }
            let separator = [":", "—", "–", "-"].first { rest.hasPrefix($0) }
            let verbs = ["will ", "should ", "needs to ", "is going to ", "are going to "]
            name = name.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, name.count <= 60 {
                if let separator {
                    rest = String(rest.dropFirst(separator.count)).trimmingCharacters(in: .whitespaces)
                    owner = name
                    text = rest
                } else if colon || verbs.contains(where: { rest.lowercased().hasPrefix($0) }) {
                    owner = name
                    text = rest
                }
            }
        }
        var due: String?
        if text.hasSuffix(".") , text.dropLast().hasSuffix(")") { text.removeLast() }
        if text.hasSuffix(")"), let open = text.range(of: "(", options: .backwards) {
            let inside = text[open.upperBound..<text.index(before: text.endIndex)].trimmingCharacters(in: .whitespaces)
            let lowered = inside.lowercased()
            for prefix in ["due:", "due by", "due on", "due", "by"] where lowered.hasPrefix(prefix) {
                let rest = inside.dropFirst(prefix.count)
                guard rest.first.map({ $0 == " " || $0 == ":" }) == true || prefix.hasSuffix(":") else { continue }
                let date = rest.trimmingCharacters(in: CharacterSet(charactersIn: " :"))
                // "(by Friday)" is a date; "(by phone)" is not.
                if !date.isEmpty, date.count <= 80, prefix != "by" || looksLikeADate(date) {
                    due = date
                    text = text[..<open.lowerBound].trimmingCharacters(in: .whitespaces)
                }
                break
            }
        }
        text = plain(text)
        if let name = owner, ["unassigned", "nobody", "no owner", "none", "tbd", "owner"].contains(name.lowercased()) { owner = nil }
        guard !text.isEmpty else { return nil }
        let mine = owner.map { ["you", "me", "i"].contains($0.lowercased()) } ?? false
        return ActionItem(text: text, owner: mine ? "You" : owner, mine: mine, due: due)
    }

    private static func looksLikeADate(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains(where: \.isNumber) { return true }
        let words = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "mon", "tue", "tues", "wed",
                     "thu", "thur", "thurs", "fri", "sat", "sun", "today", "tonight", "tomorrow", "week", "month", "quarter",
                     "year", "end", "eod", "eow", "eom", "noon", "midnight", "morning", "afternoon", "evening", "next", "this",
                     "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
                     "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
                     "q1", "q2", "q3", "q4", "launch", "release", "sprint", "then", "close"]
        return lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { words.contains(String($0)) }
    }

    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
    }
}
