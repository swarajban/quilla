import Foundation

/// The Markdown a summary or note is written in, parsed for the reader: the
/// blocks and inline styles people and summary models really use, with
/// everything else left as the text it is.
enum Markdown {
    struct Style: OptionSet, Hashable, Sendable {
        let rawValue: Int
        static let bold = Style(rawValue: 1)
        static let italic = Style(rawValue: 2)
        static let code = Style(rawValue: 4)
        static let strike = Style(rawValue: 8)
    }

    struct Span: Equatable, Sendable {
        var text: String
        var style: Style = []
        var link: URL?
    }

    enum Marker: Equatable, Sendable {
        case bullet, number(String), task(done: Bool)
    }

    enum Block: Equatable, Sendable {
        case heading(Int, String)
        case paragraph(String)
        case item(depth: Int, marker: Marker, text: String)
        case quote(String)
        case code(String)
        /// Rows of cells; the first row is the header.
        case table([[String]])
        case rule
    }

    // MARK: - Blocks

    static func blocks(_ text: String) -> [Block] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks = [Block]()
        var paragraph = [String]()
        var indents = [Int]()
        var blank = true
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        var next = 0
        while next < lines.count {
            let raw = lines[next]
            let line = raw.trimmingCharacters(in: .whitespaces)
            let indent = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            let afterBlank = blank
            blank = line.isEmpty
            next += 1
            if line.isEmpty {
                flush()
            } else if let fence = ["```", "~~~"].first(where: { line.hasPrefix($0) }) {
                flush()
                indents = []
                var code = [String]()
                while next < lines.count, !lines[next].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[next])
                    next += 1
                }
                next += 1
                blocks.append(.code(code.joined(separator: "\n")))
            } else if let heading = heading(line) {
                flush()
                indents = []
                blocks.append(heading)
            } else if isRule(line) {
                flush()
                indents = []
                blocks.append(.rule)
            } else if line.hasPrefix(">") {
                flush()
                indents = []
                var quote = [unquoted(line)]
                while next < lines.count, lines[next].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quote.append(unquoted(lines[next].trimmingCharacters(in: .whitespaces)))
                    next += 1
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
            } else if line.contains("|"), next < lines.count, isTableRule(lines[next]) {
                flush()
                indents = []
                var rows = [cells(line)]
                next += 1
                while next < lines.count, lines[next].contains("|") {
                    rows.append(cells(lines[next]))
                    next += 1
                }
                let width = rows[0].count
                blocks.append(.table(rows.map { Array(($0 + Array(repeating: "", count: width)).prefix(width)) }))
            } else if let (marker, body) = item(line) {
                flush()
                while let last = indents.last, last > indent { indents.removeLast() }
                if indents.last != indent { indents.append(indent) }
                blocks.append(.item(depth: min(indents.count - 1, 4), marker: marker, text: body))
            } else if paragraph.isEmpty, !afterBlank, indent > 0, case .item(let depth, let marker, let body)? = blocks.last {
                blocks[blocks.count - 1] = .item(depth: depth, marker: marker, text: body + " " + line)
            } else {
                if paragraph.isEmpty { indents = [] }
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }

    private static func heading(_ line: String) -> Block? {
        let level = line.prefix { $0 == "#" }.count
        let rest = line.dropFirst(level)
        guard (1...6).contains(level), rest.first == " " else { return nil }
        var title = rest.trimmingCharacters(in: .whitespaces)
        if let tail = title.range(of: " #+$", options: .regularExpression) { title.removeSubrange(tail) }
        return title.isEmpty ? nil : .heading(level, title)
    }

    private static func isRule(_ line: String) -> Bool {
        let marks = line.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func unquoted(_ line: String) -> String {
        line.dropFirst().trimmingCharacters(in: .whitespaces)
    }

    private static func isTableRule(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespaces)
        return line.contains("-") && line.contains("|") && line.allSatisfy { "|:- ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var line = line.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|"), !line.hasSuffix("\\|") { line.removeLast() }
        var cells = [""]
        var escaped = false
        for character in line {
            if character == "|", !escaped {
                cells.append("")
            } else {
                if escaped, character == "|" { cells[cells.count - 1].removeLast() }
                cells[cells.count - 1].append(character)
            }
            escaped = character == "\\" && !escaped
        }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func item(_ line: String) -> (Marker, String)? {
        guard let space = line.firstIndex(of: " ") else { return nil }
        let mark = line[..<space]
        let body = line[space...].trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        if ["-", "*", "+", "•"].contains(mark) {
            for (box, done) in [("[ ]", false), ("[x]", true), ("[X]", true)] where body.hasPrefix(box + " ") {
                return (.task(done: done), body.dropFirst(4).trimmingCharacters(in: .whitespaces))
            }
            return (.bullet, body)
        }
        let digits = mark.dropLast()
        if let end = mark.last, end == "." || end == ")", (1...9).contains(digits.count),
           digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return (.number(String(digits)), body)
        }
        return nil
    }

    // MARK: - Inline

    /// The styled runs of one block's text.
    static func inline(_ text: String) -> [Span] {
        var spans = [Span]()
        scan(Array(text), [], nil, &spans)
        return spans.reduce(into: []) { merged, span in
            if let last = merged.last, last.style == span.style, last.link == span.link {
                merged[merged.count - 1].text += span.text
            } else if !span.text.isEmpty {
                merged.append(span)
            }
        }
    }

    /// A block's text as it reads, without the markup.
    static func plain(_ text: String) -> String {
        inline(text).map(\.text).joined()
    }

    /// Links open in a browser or mail only; anything else stays plain text.
    static func destination(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.contains(where: { $0.isWhitespace }), let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme),
              scheme == "mailto" || url.host?.isEmpty == false else { return nil }
        return url
    }

    private static func scan(_ text: [Character], _ style: Style, _ link: URL?, _ spans: inout [Span]) {
        var plain = ""
        func flush() {
            if !plain.isEmpty { spans.append(Span(text: plain, style: style, link: link)) }
            plain = ""
        }
        func find(_ mark: [Character], from start: Int) -> Int? {
            guard start <= text.count - mark.count else { return nil }
            return (start...(text.count - mark.count)).first { Array(text[$0..<($0 + mark.count)]) == mark }
        }
        var at = 0
        scanning: while at < text.count {
            let character = text[at]
            let rest = text.count - at
            if character == "\\", rest > 1, text[at + 1].isPunctuation || text[at + 1].isSymbol {
                plain.append(text[at + 1])
                at += 2
            } else if character == "`" {
                let ticks = text[at...].prefix { $0 == "`" }.count
                if let close = find(Array(repeating: "`", count: ticks), from: at + ticks) {
                    flush()
                    spans.append(Span(text: String(text[(at + ticks)..<close]).trimmingCharacters(in: .whitespaces),
                                      style: style.union(.code), link: link))
                    at = close + ticks
                } else {
                    plain.append(contentsOf: text[at..<(at + ticks)])
                    at += ticks
                }
            } else if character == "<", rest >= 4, String(text[at..<(at + 4)]) == "<!--" {
                at = find(Array("-->"), from: at + 4).map { $0 + 3 } ?? text.count
            } else if character == "<", link == nil, let close = find([">"], from: at + 1),
                      let url = destination(String(text[(at + 1)..<close])) {
                flush()
                spans.append(Span(text: String(text[(at + 1)..<close]), style: style, link: url))
                at = close + 1
            } else if character == "[", let close = bracket(text, from: at), close + 1 < text.count, text[close + 1] == "(",
                      let end = find([")"], from: close + 2) {
                flush()
                let target = String(text[(close + 2)..<end]).split(separator: " ").first.map(String.init) ?? ""
                scan(Array(text[(at + 1)..<close]), style, link ?? destination(target), &spans)
                at = end + 1
            } else if character == "h", link == nil, at == 0 || !(text[at - 1].isLetter || text[at - 1].isNumber),
                      let end = bareLink(text, from: at), let url = destination(String(text[at..<end])) {
                flush()
                spans.append(Span(text: String(text[at..<end]), style: style, link: url))
                at = end
            } else if "*_~".contains(character) {
                let run = text[at...].prefix { $0 == character }.count
                let inWord = at > 0 && (text[at - 1].isLetter || text[at - 1].isNumber)
                for width in [2, 1] where width <= run && (character != "~" || width == 2)
                    && at + run < text.count && !text[at + run].isWhitespace && !(character == "_" && inWord) {
                    guard let close = closer(text, character, width, from: at + run) else { continue }
                    flush()
                    let added: Style = character == "~" ? .strike : width == 2 ? .bold : .italic
                    scan(Array(text[(at + width)..<close]), style.union(added), link, &spans)
                    at = close + width
                    continue scanning
                }
                plain.append(contentsOf: text[at..<(at + run)])
                at += run
            } else {
                plain.append(character)
                at += 1
            }
        }
        flush()
    }

    /// The end of the last run of `width` marks that can close emphasis opened before `start`.
    private static func closer(_ text: [Character], _ mark: Character, _ width: Int, from start: Int) -> Int? {
        var at = start + 1
        while at < text.count {
            if text[at] == "`", let close = text[(at + 1)...].firstIndex(of: "`") {
                at = close + 1
            } else if text[at] == mark {
                let run = text[at...].prefix { $0 == mark }.count
                let after = at + run
                let wordAfter = after < text.count && (text[after].isLetter || text[after].isNumber)
                if run >= width, !text[at - 1].isWhitespace, !(mark == "_" && wordAfter) { return after - width }
                at = after
            } else {
                at += 1
            }
        }
        return nil
    }

    private static func bracket(_ text: [Character], from start: Int) -> Int? {
        var depth = 0
        for at in start..<text.count {
            if text[at] == "[" { depth += 1 }
            if text[at] == "]" {
                depth -= 1
                if depth == 0 { return at }
            }
        }
        return nil
    }

    private static func bareLink(_ text: [Character], from start: Int) -> Int? {
        guard ["https://", "http://"].contains(where: { String(text[start...].prefix($0.count)) == $0 }) else { return nil }
        var end = start
        while end < text.count, !text[end].isWhitespace, !"<>\"".contains(text[end]) { end += 1 }
        while end > start, ".,;:!?)]'*_".contains(text[end - 1]) {
            if text[end - 1] == ")", text[start..<end].filter({ $0 == "(" }).count >= text[start..<end].filter({ $0 == ")" }).count { break }
            end -= 1
        }
        return end
    }
}
