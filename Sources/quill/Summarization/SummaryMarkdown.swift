import Foundation

/// What a provider wrote, made safe and tidy before it is stored, shown or
/// mirrored into a notes vault.
enum SummaryMarkdown {
    struct Cleaned: Equatable, Sendable {
        var title: String?
        var body: String
    }

    /// The stored form of a provider's reply. With `titled`, a leading
    /// `# Title` line is lifted out of the body.
    static func clean(_ reply: String, titled: Bool) -> Cleaned {
        var lines = unfenced(sanitize(reply))
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { trimmedEnd(String($0)) }
        while let first = lines.first, first.isEmpty || isPreamble(first, next: lines.dropFirst().first { !$0.isEmpty }) {
            lines.removeFirst()
        }
        var title: String?
        if titled, let first = lines.first, first.hasPrefix("# ") {
            title = Self.title(String(first.dropFirst(2)))
            lines.removeFirst()
        }
        var body = [String]()
        var fenced = false
        for raw in lines {
            let fence = raw.hasPrefix("```") || raw.hasPrefix("~~~")
            let line = fenced || fence ? raw : tidy(raw)
            if fence { fenced.toggle() }
            if fenced, !fence {
                body.append(line)
                continue
            }
            if line.isEmpty, body.last?.isEmpty != false { continue }
            if !fence, heading(line) != nil, let last = body.last, !last.isEmpty { body.append("") }
            body.append(line)
        }
        while body.last?.isEmpty == true { body.removeLast() }
        return Cleaned(title: title, body: body.joined(separator: "\n"))
    }

    /// A title fit for a list row: one line, no Markdown, no wrapping quotes,
    /// and nil when the provider only wrote a placeholder.
    static func title(_ raw: String) -> String? {
        var title = raw.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while title.hasPrefix("#") { title = String(title.dropFirst()).trimmingCharacters(in: .whitespaces) }
        for prefix in ["Title:", "title:"] where title.hasPrefix(prefix) {
            title = String(title.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        let quotes = CharacterSet(charactersIn: "\"'“”‘’«»")
        title = title.trimmingCharacters(in: quotes).trimmingCharacters(in: .whitespaces)
        while title.hasSuffix(".") || title.hasSuffix(":") { title = String(title.dropLast()) }
        let placeholders = ["", "meeting", "meeting summary", "meeting notes", "summary", "notes", "untitled", "title"]
        guard !placeholders.contains(title.lowercased()) else { return nil }
        guard title.count > 90 else { return title }
        let cut = title.prefix(90)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return words.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The text of a heading line and its level, or nil for any other line.
    static func heading(_ line: String) -> (level: Int, text: String)? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        var text = line.dropFirst(level).trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text = String(text.dropLast()) }
        text = text.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
        while text.hasSuffix(":") { text = String(text.dropLast()) }
        return text.isEmpty ? nil : (level, text)
    }

    /// The text of a top-level list item, or nil for any other line.
    static func bullet(_ line: String) -> String? {
        for marker in ["- ", "* ", "• ", "– ", "+ "] where line.hasPrefix(marker) {
            return line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// Belt-and-braces output hygiene for when the model gets talked into
    /// mischief anyway: summary.md lands in the user's Obsidian vault, which
    /// fetches remote images on open, an exfiltration channel. Images,
    /// Obsidian embeds, links, and HTML are rewritten to plain text before
    /// the summary is written or mirrored.
    static func sanitize(_ text: String) -> String {
        var out = text
        // Obsidian embeds: ![[target]] → target
        out = out.replacingOccurrences(
            of: #"!\[\[([^\]]*)\]\]"#, with: "$1", options: .regularExpression)
        // Markdown images: ![alt](url) → alt
        out = out.replacingOccurrences(
            of: #"!\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        // Markdown links: [text](url) → text
        out = out.replacingOccurrences(
            of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        // HTML tags (incl. <img>) and autolinks: drop the tag
        let name = #"[A-Za-z][A-Za-z0-9:-]*"#
        let attribute = #"[A-Za-z_:][A-Za-z0-9_.:-]*"#
        let attributeNames = #"(?:[\s/]+\#(attribute))+"#
        let value = #"\s*=\s*(?:"[^"]*"|'[^']*'|[^\s<>"']++)"#
        let tag = #"</?\#(name)(?:[ \t]+\#(attribute))?\s*/?>"#
        let flagTag = #"(?<!\w)<\#(name)\#(attributeNames)\s*/?>"#
        let attributedTag = #"<\#(name)(?:\#(attributeNames)\#(value))+(?:\#(attributeNames))?\s*/?>"#
        let image = #"<(?i:img)(?=[\s/])(?:(?:"[^"]*"|'[^']*'|[^<>"'])*|[^<>]*)>"#
        let autolink = #"<(?:(?:[A-Za-z][A-Za-z0-9+.-]*:|(?i:www\.))[^\s<>]*|[^\s<>@]+@[^\s<>@]+)>"#
        out = out.replacingOccurrences(
            of: [image, tag, flagTag, attributedTag, autolink, #"<[!?][^>]*>"#].joined(separator: "|"),
            with: "", options: .regularExpression)
        return out
    }

    /// Some models wrap the whole reply in one code fence. A reply that is a
    /// single fenced block is unwrapped; fences inside a reply are kept.
    private static func unfenced(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2, let first = lines.first, let last = lines.last,
              first.hasPrefix("```"), last.trimmingCharacters(in: .whitespaces) == "```",
              !lines.dropFirst().dropLast().contains(where: { $0.hasPrefix("```") }) else { return trimmed }
        lines.removeFirst()
        lines.removeLast()
        return lines.joined(separator: "\n")
    }

    /// One line with trailing space removed and a list marker the reader,
    /// the web library and a notes vault all draw the same way. Indentation
    /// is kept so nested lists survive.
    private static func tidy(_ line: String) -> String {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        let rest = line.dropFirst(indent.count)
        for marker in ["* ", "• ", "– ", "+ "] where rest.hasPrefix(marker) {
            return indent + "- " + rest.dropFirst(marker.count).drop { $0 == " " }
        }
        return line
    }

    private static func trimmedEnd(_ line: String) -> String {
        var line = line
        while let last = line.last, last == " " || last == "\t" { line.removeLast() }
        return line
    }

    /// "Here is the summary:" and its cousins, which add nothing to a note.
    private static func isPreamble(_ line: String, next: String?) -> Bool {
        guard line.hasSuffix(":"), line.count < 90, heading(line) == nil, bullet(line) == nil,
              let next, heading(next) != nil else { return false }
        let lowered = line.lowercased()
        return ["here is", "here's", "here are", "sure", "certainly", "okay", "ok,", "below is"].contains { lowered.hasPrefix($0) }
    }
}
