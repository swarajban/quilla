import Foundation

/// An answer broken into what the panel draws. Citations are recognised
/// only when they name a turn that was really sent; anything else the
/// model put in square brackets stays ordinary text or is dropped.
enum AskMarkup {
    enum Run: Equatable, Sendable {
        case text(String, bold: Bool = false, italic: Bool = false, code: Bool = false)
        case cite(AskRef)
    }

    enum Block: Equatable, Sendable {
        case paragraph([Run])
        case heading([Run])
        case bullet([Run], marker: String)
        case code(String)
    }

    /// The tags inside one pair of square brackets, or nil when it is not a
    /// citation at all: "T4", "T4, T7", "T4-T6", "M2.T4", "M2".
    static func refs(_ inner: Substring) -> [AskRef]? {
        var out = [AskRef]()
        for part in inner.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " }) {
            let ends = part.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "–" || $0 == "—" })
            guard (1...2).contains(ends.count), let first = ref(ends[0], meeting: nil) else { return nil }
            guard ends.count == 2 else { out.append(first); continue }
            guard first.turn > 0, let last = ref(ends[1], meeting: first.meeting), last.meeting == first.meeting,
                  last.turn >= first.turn else { return nil }
            for turn in first.turn...min(last.turn, first.turn + 11) { out.append(AskRef(meeting: first.meeting, turn: turn)) }
        }
        return out.isEmpty ? nil : out
    }

    private static func ref(_ text: Substring, meeting inherited: Int?) -> AskRef? {
        func number(_ digits: Substring) -> Int? {
            !digits.isEmpty && digits.count <= 6 && digits.allSatisfy { $0.isASCII && $0.isNumber } ? Int(digits) : nil
        }
        var rest = text
        var meeting = inherited ?? 0
        if rest.first == "M" || rest.first == "m" {
            let digits = rest.dropFirst().prefix { $0.isASCII && $0.isNumber }
            guard let value = number(digits), value > 0 else { return nil }
            meeting = value
            rest = rest.dropFirst(1 + digits.count)
            if rest.isEmpty { return inherited == nil ? AskRef(meeting: meeting, turn: 0) : nil }
            guard rest.first == "." || rest.first == ":" else { return nil }
            rest = rest.dropFirst()
        }
        if rest.first == "T" || rest.first == "t" {
            rest = rest.dropFirst()
        } else if inherited == nil {
            return nil
        }
        guard let turn = number(rest), turn > 0 else { return nil }
        return AskRef(meeting: meeting, turn: turn)
    }

    /// Every valid citation in an answer, in order of first appearance.
    static func citations(in answer: String, allowed: (AskRef) -> Bool) -> [AskRef] {
        var seen = Set<AskRef>()
        var out = [AskRef]()
        for case .cite(let ref) in inline(answer[...], allowed: allowed, styled: false) where seen.insert(ref).inserted {
            out.append(ref)
        }
        return out
    }

    static func blocks(_ answer: String, allowed: (AskRef) -> Bool) -> [Block] {
        var out = [Block]()
        var paragraph = [Substring]()
        var code: [Substring]?
        func flush() {
            guard !paragraph.isEmpty else { return }
            out.append(.paragraph(inline(paragraph.joined(separator: " ")[...], allowed: allowed)))
            paragraph.removeAll()
        }
        for raw in answer.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.drop(while: { $0 == " " || $0 == "\t" })
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                if let lines = code {
                    out.append(.code(lines.joined(separator: "\n")))
                    code = nil
                } else {
                    flush()
                    code = []
                }
            } else if code != nil {
                code?.append(raw)
            } else if line.isEmpty {
                flush()
            } else if line.hasPrefix("#") {
                flush()
                out.append(.heading(inline(line.drop(while: { $0 == "#" || $0 == " " }), allowed: allowed)))
            } else if let item = bullet(line) {
                flush()
                out.append(.bullet(inline(item.text, allowed: allowed), marker: item.marker))
            } else {
                paragraph.append(line)
            }
        }
        if let code { out.append(.code(code.joined(separator: "\n"))) }
        flush()
        return out
    }

    private static func bullet(_ line: Substring) -> (marker: String, text: Substring)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") { return ("•", line.dropFirst(2)) }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        let rest = line.dropFirst(digits.count)
        guard !digits.isEmpty, digits.count <= 3, rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return ("\(digits).", rest.dropFirst(2))
    }

    /// Bold, italic, inline code and citations. A bracket that names a turn
    /// which was never sent is removed, so a wrong citation cannot be shown.
    static func inline(_ text: Substring, allowed: (AskRef) -> Bool, styled: Bool = true) -> [Run] {
        var out = [Run]()
        var buffer = ""
        var bold = false, italic = false, code = false
        func flush() {
            guard !buffer.isEmpty else { return }
            out.append(.text(buffer, bold: bold, italic: italic, code: code))
            buffer = ""
        }
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let rest = text[index...]
            if styled, character == "`" {
                flush()
                code.toggle()
                index = text.index(after: index)
            } else if code {
                buffer.append(character)
                index = text.index(after: index)
            } else if styled, rest.hasPrefix("**") {
                flush()
                bold.toggle()
                index = text.index(index, offsetBy: 2)
            } else if styled, character == "*", italic || emphasis(rest) {
                flush()
                italic.toggle()
                index = text.index(after: index)
            } else if character == "[", let close = rest.firstIndex(of: "]"),
                      text.distance(from: index, to: close) <= 80, let refs = refs(text[text.index(after: index)..<close]) {
                let valid = refs.filter(allowed)
                if valid.isEmpty {
                    if buffer.hasSuffix(" ") { buffer.removeLast() }
                } else {
                    flush()
                    for ref in valid where out.last != .cite(ref) { out.append(.cite(ref)) }
                }
                index = text.index(after: close)
            } else {
                buffer.append(character)
                index = text.index(after: index)
            }
        }
        flush()
        return out
    }

    /// The answer as plain text for the clipboard: citation tags removed,
    /// everything else exactly as written.
    static func plain(_ answer: String) -> String {
        answer.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            inline(line, allowed: { _ in false }, styled: false).map { run -> String in
                if case .text(let text, _, _, _) = run { return text }
                return ""
            }.joined()
        }.joined(separator: "\n")
    }

    /// A lone asterisk opens italics only when a matching one closes the
    /// phrase on the same line; "5 * 3" stays as written.
    private static func emphasis(_ rest: Substring) -> Bool {
        let after = rest.dropFirst()
        guard let first = after.first, first != " ", first != "*", let close = after.firstIndex(of: "*") else { return false }
        return after[..<close].last != " "
    }
}

/// Where a citation leads: one turn of one meeting's transcript.
struct AskJump: Equatable, Sendable {
    let id = UUID()
    let meeting: URL
    /// The segment index when the answer was written.
    let turn: Int
    let startMs: Int

    /// The segment to show now. A transcript published again later may have
    /// shifted, so the start time decides when the index no longer matches.
    func index(in starts: [Int]) -> Int? {
        if starts.indices.contains(turn), starts[turn] == startMs { return turn }
        if let exact = starts.firstIndex(of: startMs) { return exact }
        return starts.indices.min { abs(starts[$0] - startMs) < abs(starts[$1] - startMs) }
    }
}
