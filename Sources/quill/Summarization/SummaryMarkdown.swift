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

    /// The text of a top-level list item, bulleted or numbered, or nil for
    /// any other line.
    static func bullet(_ line: String) -> String? {
        for marker in ["- ", "* ", "• ", "– ", "+ "] where line.hasPrefix(marker) {
            return line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        let rest = line.dropFirst(digits.count)
        guard (1...3).contains(digits.count), let mark = rest.first, mark == "." || mark == ")",
              rest.dropFirst().first == " " else { return nil }
        return rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
    }

    /// The text of a line that is nothing but bold, which some providers
    /// write where a heading was asked for.
    static func boldLine(_ line: String) -> String? {
        guard line.hasPrefix("**"), line.hasSuffix("**"), line.count > 4 else { return nil }
        let inner = line.dropFirst(2).dropLast(2)
        guard !inner.contains("**") else { return nil }
        let text = inner.trimmingCharacters(in: CharacterSet(charactersIn: " :"))
        return text.isEmpty ? nil : text
    }

    /// Belt-and-braces output hygiene for when the model gets talked into
    /// mischief anyway: summary.md lands in the user's Obsidian vault, which
    /// fetches remote images on open, an exfiltration channel. Rather than
    /// recognize every way Markdown can spell an image or a link, the syntax
    /// itself is defused: nothing can be an image, no link or reference can
    /// carry a web address, and real HTML elements are dropped. Ordinary text
    /// that only looks like markup (`<TBD>`, `Result<String>`, `handlers[0](event)`,
    /// an address in angle brackets) is left as written.
    static func sanitize(_ text: String) -> String {
        var out = text
        // Obsidian embeds: ![[target]] → target
        out = out.replacingOccurrences(
            of: #"!\[\[([^\[\]]*)\]\]"#, with: "$1", options: .regularExpression)
        // Reference definitions that point at the web, which would otherwise
        // turn a harmless-looking [text][ref] back into a link.
        out = out.replacingOccurrences(
            of: #"(?m)^[ \t]{0,3}(?:[>*+-][ \t]{0,3}){0,8}\[(?:\\.|[^\[\]\n\\])+\]:[ \t]*\n?[ \t]*<?\#(web)[^\n]*$"#, with: "",
            options: .regularExpression)
        // No image of any spelling (inline, nested brackets, reference-style),
        // and inline links to the web: [text](address) → text
        out = unlinked(out)
        // HTML elements (incl. <img>), comments and web autolinks: drop the tag
        // What counts as markup, and what is only someone writing a
        // comparison: a bare <name> or a well-formed <name attribute=value>
        // is a tag when the name is a real element, which keeps <TBD>,
        // Result<String> and "p95<limit and retries=3, which is >2x". A
        // tag-shaped run of ANY name is dropped when it assigns a value that
        // is quoted or reads like an address, a style or a script, however
        // sloppily it is written, because any element can carry a style or
        // a source that fetches.
        let element = #"(?i:\#(elements))"#
        let name = #"[A-Za-z][A-Za-z0-9:-]*"#
        let attribute = #"[A-Za-z_:][A-Za-z0-9_.:-]*"#
        let attributeNames = #"(?:[\s/]+\#(attribute))+"#
        let value = #"\s*=\s*(?:"[^"]*"|'[^']*'|[^\s<>"']++)"#
        let tag = #"<\#(element)(?:[ \t]+\#(attribute))?\s*/?>|</\#(name)\s*>"#
        let flagTag = #"(?<!\w)<\#(element)\#(attributeNames)\s*/?>"#
        let attributedTag = #"<\#(element)(?:\#(attributeNames)\#(value))+(?:\#(attributeNames))?\s*/?>"#
        let riskyValue = #"(?:"[^"]*"|'[^']*'|[^\s<>"'=:/\\(&]*+[:/\\(&])"#
        let tagEnd = #"(?:"[^"]*"|'[^']*'|[^<>"'])*+>"#
        let looseTag = #"<\#(name)[\s/](?=\#(tagEnd))[^<>"']*?=\s*\#(riskyValue)\#(tagEnd)"#
        let image = #"<(?i:img)(?=[\s/])(?:(?:"[^"]*"|'[^']*'|[^<>"'])*|[^<>]*)>"#
        let autolink = #"<\#(web)[^\s<>]*>"#
        out = out.replacingOccurrences(
            of: [image, tag, flagTag, attributedTag, looseTag, autolink, #"<[!?][^<>]*>"#].joined(separator: "|"),
            with: "", options: .regularExpression)
        // An address in angle brackets is contact detail, not markup.
        out = out.replacingOccurrences(
            of: #"<([^\s<>@]+@[^\s<>@]+)>"#, with: "$1", options: .regularExpression)
        return out
    }

    /// How a destination that leaves the machine starts: a scheme followed by
    /// a slash, a protocol-relative or www address, or a scheme that needs no
    /// slashes. "note: later" and "event" are not destinations.
    private static let web = #"(?:[A-Za-z][A-Za-z0-9+.-]*:[/\\]|[/\\]{2}|(?i:www\.|mailto:|tel:|sms:|data:|javascript:|vbscript:|blob:|obsidian:))"#

    /// Every HTML element a renderer might act on. A name outside this list
    /// in angle brackets is a placeholder or a generic type, and stays.
    private static let elements = [
        "a", "abbr", "acronym", "address", "applet", "area", "article", "aside", "audio", "b", "base", "basefont",
        "bdi", "bdo", "bgsound", "big", "blink", "blockquote", "body", "dir", "keygen", "listing", "nobr", "noembed",
        "noframes", "plaintext", "spacer", "xmp",
        "br", "button", "canvas", "caption", "center", "cite", "code", "col", "colgroup", "data", "datalist", "dd",
        "del", "details", "dfn", "dialog", "div", "dl", "dt", "em", "embed", "fieldset", "figcaption", "figure",
        "font", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hgroup",
        "hr", "html", "i", "iframe", "image", "img", "input", "ins", "kbd", "label", "legend", "li", "link", "main",
        "map", "mark", "marquee", "math", "menu", "meta", "meter", "nav", "noscript", "object", "ol", "optgroup",
        "option", "output", "p", "param", "picture", "pre", "progress", "q", "rp", "rt", "ruby", "s", "samp",
        "script", "search", "section", "select", "slot", "small", "source", "span", "strike", "strong", "style",
        "sub", "summary", "sup", "svg", "table", "tbody", "td", "template", "textarea", "tfoot", "th", "thead",
        "time", "title", "tr", "track", "tt", "u", "ul", "use", "var", "video", "wbr",
    ].sorted { $0.count > $1.count }.joined(separator: "|") + #")(?![A-Za-z0-9:-]"#

    /// One pass over the text, linear in its length whatever it holds: drop
    /// every `!` that would make a bracket an image, and unwrap inline links
    /// whose destination is a web address, however the text is bracketed and
    /// however the address is parenthesized. A bracket followed by
    /// parentheses that hold anything else is not touched.
    private static func unlinked(_ text: String) -> String {
        let characters = Array(text)
        // The parenthesis that closes each opening one, found once for the
        // whole text so that a page of unclosed "](" costs nothing extra.
        var closes = [Int: Int](), open = [Int](), newlines = [Int](repeating: 0, count: characters.count + 1)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            newlines[index + 1] = newlines[index] + (character.isNewline ? 1 : 0)
            if character == "\\", index + 1 < characters.count {
                newlines[index + 2] = newlines[index + 1] + (characters[index + 1].isNewline ? 1 : 0)
                index += 2
                continue
            }
            if character == "(" { open.append(index) } else if character == ")", let start = open.popLast() { closes[start] = index }
            index += 1
        }

        var out = [Character]()
        out.reserveCapacity(characters.count)
        index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "[" {
                while out.last == "!" { out.removeLast() }
            }
            guard character == "]", index + 1 < characters.count, characters[index + 1] == "(",
                  let close = closes[index + 1], newlines[close] - newlines[index] <= 2,
                  isWeb(characters[(index + 2)..<close]) else {
                out.append(character)
                index += 1
                continue
            }
            // Drop the bracket that opened this link's text, if there is one.
            var depth = 1, back = out.count - 1
            while back >= 0, out.count - back < 2_000, depth > 0 {
                if out[back] == "]" { depth += 1 } else if out[back] == "[" { depth -= 1 }
                if depth > 0 { back -= 1 }
            }
            if depth == 0, back >= 0 { out.remove(at: back) } else { out.append("]") }
            index = close + 1
        }
        return String(out)
    }

    /// Whether a link destination leaves the machine. The same rule as
    /// `web`, read through backslash escapes and character references, which
    /// are other ways to spell the same address.
    private static func isWeb(_ destination: ArraySlice<Character>) -> Bool {
        let start = String(destination.drop { $0.isWhitespace || $0 == "<" }.prefix(40).filter { $0 != "\\" }).lowercased()
        guard let first = start.first else { return false }
        if start.hasPrefix("//") || start.contains("&#") || start.contains("&colon;") || start.contains("&sol;") { return true }
        if destination.drop(while: { $0.isWhitespace || $0 == "<" }).prefix(2).elementsEqual(["\\", "\\"]) { return true }
        if ["www.", "mailto:", "tel:", "sms:", "data:", "javascript:", "vbscript:", "blob:", "obsidian:"]
            .contains(where: start.hasPrefix) { return true }
        guard first.isASCII, first.isLetter else { return false }
        let scheme = start.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }
        return start.dropFirst(scheme.count).hasPrefix(":/")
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
