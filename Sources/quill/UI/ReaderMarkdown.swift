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
        if let end = mark.last, end == "." || end == ")", (1...3).contains(digits.count),
           digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return (.number(String(digits)), body)
        }
        return nil
    }

    /// The text a block shows, markup removed, for looking words up in it.
    static func words(of block: Block) -> String {
        switch block {
        case .heading(_, let text), .paragraph(let text), .quote(let text), .item(_, _, let text): plain(text)
        case .code(let text): text
        case .table(let rows): rows.map { $0.map(plain).joined(separator: " ") }.joined(separator: "\n")
        case .rule: ""
        }
    }

    /// The first block holding any of `marks`, ignoring case and accents.
    static func first(holding marks: [String], in blocks: [Block]) -> Int? {
        guard !marks.isEmpty else { return nil }
        return blocks.firstIndex { block in
            let text = words(of: block)
            return marks.contains { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    // MARK: - Inline

    /// The styled runs of one block's text. A run with a link always shows its
    /// real destination: `[words](address)` reads "words (address)", so what
    /// is shown is where it goes.
    static func inline(_ text: String) -> [Span] {
        var spans = [Span]()
        if text.count > limit {
            spans.append(Span(text: text))
        } else {
            scan(Array(text), [], depth: 0, inLink: false, &spans)
        }
        return spans.reduce(into: []) { merged, span in
            if let last = merged.last, last.style == span.style, last.link == span.link {
                merged[merged.count - 1].text += span.text
            } else if !span.text.isEmpty {
                merged.append(span)
            }
        }
    }

    /// Longer text than this is shown without inline styles.
    static let limit = 200_000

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

    private static func word(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// One pass over `text`. Every search for a closing mark that fails is
    /// remembered, so text full of unmatched marks is still read in linear time.
    private static func scan(_ text: [Character], _ style: Style, depth: Int, inLink: Bool, _ spans: inout [Span]) {
        var plain = ""
        var dead = [String: Int]()
        var brackets: [Int: Int]?
        func flush() {
            if !plain.isEmpty { spans.append(Span(text: plain, style: style)) }
            plain = ""
        }
        func find(_ mark: [Character], from start: Int) -> Int? {
            let key = String(mark)
            if let failed = dead[key], start >= failed { return nil }
            var at = start
            while at + mark.count <= text.count {
                if text[at] == mark[0], Array(text[at..<(at + mark.count)]) == mark { return at }
                at += 1
            }
            dead[key] = min(start, dead[key] ?? start)
            return nil
        }
        /// The start of the last `width` marks of the first run that can close emphasis opened before `start`.
        func closer(_ mark: Character, _ width: Int, from start: Int) -> Int? {
            let key = "\(mark)\(width)"
            if let failed = dead[key], start >= failed { return nil }
            var at = start + 1
            while at < text.count {
                if text[at] == "`", let close = find(["`"], from: at + 1) {
                    at = close + 1
                } else if text[at] == mark {
                    let run = text[at...].prefix { $0 == mark }.count
                    let after = at + run
                    if run >= width, !text[at - 1].isWhitespace, !(mark == "_" && after < text.count && word(text[after])) {
                        return after - width
                    }
                    at = after
                } else {
                    at += 1
                }
            }
            dead[key] = min(start, dead[key] ?? start)
            return nil
        }
        func bracket(from start: Int) -> Int? {
            if brackets == nil {
                var pairs = [Int: Int](), open = [Int]()
                for (index, character) in text.enumerated() {
                    if character == "[" { open.append(index) }
                    if character == "]", let start = open.popLast() { pairs[start] = index }
                }
                brackets = pairs
            }
            return brackets?[start]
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
                                      style: style.union(.code)))
                    at = close + ticks
                } else {
                    plain.append(contentsOf: text[at..<(at + ticks)])
                    at += ticks
                }
            } else if character == "<", rest >= 4, text[at + 1] == "!", text[at + 2] == "-", text[at + 3] == "-",
                      let close = find(Array("-->"), from: at + 4) {
                at = close + 3
            } else if character == "<", !inLink, rest > 8, text[at + 1] == "h" || text[at + 1] == "m",
                      let close = find([">"], from: at + 1), let url = destination(String(text[(at + 1)..<close])) {
                flush()
                spans.append(Span(text: String(text[(at + 1)..<close]), style: style, link: url))
                at = close + 1
            } else if character == "[", !inLink, let close = bracket(from: at), close + 1 < text.count, text[close + 1] == "(",
                      let end = find([")"], from: close + 2) {
                flush()
                let target = String(text[(close + 2)..<end]).split(separator: " ").first.map(String.init) ?? ""
                var words = [Span]()
                scan(Array(text[(at + 1)..<close]), style, depth: depth, inLink: true, &words)
                if words.map(\.text).joined() == target {
                    spans.append(Span(text: target, style: style, link: destination(target)))
                } else {
                    spans += words
                    if !target.isEmpty {
                        spans.append(Span(text: " (", style: style))
                        spans.append(Span(text: target, style: style, link: destination(target)))
                        spans.append(Span(text: ")", style: style))
                    }
                }
                at = end + 1
            } else if character == "h", !inLink, at == 0 || !word(text[at - 1]),
                      let end = bareLink(text, from: at), let url = destination(String(text[at..<end])) {
                flush()
                spans.append(Span(text: String(text[at..<end]), style: style, link: url))
                at = end
            } else if "*_~".contains(character) {
                let run = text[at...].prefix { $0 == character }.count
                let inWord = at > 0 && word(text[at - 1])
                for width in [2, 1] where depth < 6 && width <= run && (character != "~" || width == 2)
                    && at + run < text.count && !text[at + run].isWhitespace && !(character == "_" && inWord) {
                    guard let close = closer(character, width, from: at + run) else { continue }
                    let inner = Array(text[(at + width)..<close])
                    // A name like __init__ is a name, not bold.
                    if character == "_", width == 2, inner.allSatisfy({ word($0) || $0 == "_" }) { break }
                    flush()
                    let added: Style = character == "~" ? .strike : width == 2 ? .bold : .italic
                    scan(inner, style.union(added), depth: depth + 1, inLink: inLink, &spans)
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

    private static func bareLink(_ text: [Character], from start: Int) -> Int? {
        guard ["https://", "http://"].contains(where: { String(text[start...].prefix($0.count)) == $0 }) else { return nil }
        var end = start
        var open = 0, shut = 0
        while end < text.count, !text[end].isWhitespace, !"<>\"".contains(text[end]) {
            if text[end] == "(" { open += 1 }
            if text[end] == ")" { shut += 1 }
            end += 1
        }
        while end > start, ".,;:!?)]'*_".contains(text[end - 1]) {
            if text[end - 1] == ")" {
                if open >= shut { break }
                shut -= 1
            }
            end -= 1
        }
        return end
    }
}
