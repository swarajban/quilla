import Foundation

/// One searchable piece of a meeting: its title line, a stretch of the
/// summary or notes, or a few consecutive transcript turns.
struct LibraryPassage: Equatable, Sendable {
    enum Kind: Int, Sendable, CaseIterable {
        case title, summary, notes, transcript

        /// Each meeting owns `span` consecutive passage rows; a passage's kind is where in that span it sits.
        static let span = 100_000
        var slots: Range<Int> {
            switch self {
            case .title: 0..<1
            case .summary: 1..<10_000
            case .notes: 10_000..<20_000
            case .transcript: 20_000..<Self.span
            }
        }

        init(slot: Int) {
            self = Self.allCases.first { $0.slots.contains(slot) } ?? .transcript
        }
    }

    var kind: Kind
    /// One line per paragraph or transcript turn (`Speaker: words`).
    var text: String
    /// Index into the transcript's segments of this passage's first turn.
    var segment: Int?
    var startMs: Int?

    static let target = 600

    /// Everything worth searching in one meeting, in reading order.
    static func passages(title: String, started: Date, folder: String, document: LocalMeeting.Document,
                         notes: String? = nil) -> [Self] {
        let date = started.formatted(date: .complete, time: .shortened)
        var result = [Self(kind: .title, text: "\(flat(title))\n\(date)\n\(folder)")]
        result += prose(document.summary, kind: .summary)
        if let notes { result += prose(notes, kind: .notes) }
        var lines = [String](), size = 0, first = 0
        let segments = document.transcript?.segments ?? []
        for (index, segment) in segments.enumerated() {
            if lines.isEmpty { first = index }
            let line = "\(segment.displayName): \(flat(segment.text))"
            lines.append(line)
            size += line.count
            if size >= target || lines.count == 12 || index == segments.count - 1 {
                result.append(Self(kind: .transcript, text: lines.joined(separator: "\n"), segment: first,
                                   startMs: segments[first].start_ms))
                lines.removeAll(keepingCapacity: true)
                size = 0
            }
        }
        return result
    }

    private static func flat(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// The first sentence-like line of a summary, for a list row: not a heading, not a rule.
    static func preview(_ markdown: String, limit: Int = 160) -> String {
        for raw in markdown.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), line.contains(where: \.isLetter) else { continue }
            let text = plain(raw)
            if !text.isEmpty { return String(text.prefix(limit)) }
        }
        return ""
    }

    /// Markdown reduced to plain lines and grouped into passages of about `target` characters.
    static func prose(_ markdown: String, kind: Kind) -> [Self] {
        var result = [Self](), lines = [String](), size = 0
        for raw in markdown.split(whereSeparator: \.isNewline) {
            let line = plain(raw)
            guard !line.isEmpty else { continue }
            lines.append(line)
            size += line.count
            if size >= target {
                result.append(Self(kind: kind, text: lines.joined(separator: "\n")))
                lines.removeAll(keepingCapacity: true)
                size = 0
            }
        }
        if !lines.isEmpty { result.append(Self(kind: kind, text: lines.joined(separator: "\n"))) }
        return result
    }

    /// A Markdown line without heading, list, emphasis and code marks, or a
    /// trailing `<!-- 12:34 -->` note timestamp.
    static func plain(_ line: Substring) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("-->"), let open = text.range(of: "<!--", options: .backwards) {
            text = text[..<open.lowerBound].trimmingCharacters(in: .whitespaces)
        }
        while let mark = text.first, "#>".contains(mark) { text.removeFirst() }
        text = text.trimmingCharacters(in: .whitespaces)
        for bullet in ["- [ ] ", "- [x] ", "- ", "* ", "+ "] where text.hasPrefix(bullet) {
            text.removeFirst(bullet.count)
            break
        }
        for mark in ["**", "__", "`"] { text = text.replacingOccurrences(of: mark, with: "") }
        return text.trimmingCharacters(in: .whitespaces)
    }
}

/// A search result: the best matching passage of one meeting.
struct LibraryHit: Equatable, Sendable {
    /// The meeting's folder name inside the recordings folder.
    let folder: String
    let kind: LibraryPassage.Kind
    /// The matching line, shortened around its first match.
    let snippet: String
    /// Matched character ranges in `snippet`.
    let ranges: [Range<Int>]
    /// The whole passage, for callers that feed it to something other than a list row.
    let text: String
    /// The transcript segment holding the first match, as an index into the transcript.
    let segment: Int?
    /// Where the passage starts on the recording's clock.
    let startMs: Int?
    /// Higher is better.
    let score: Double
    /// How many passages of this meeting matched.
    var count = 1

    /// What to look for inside the opened meeting: the words as typed when
    /// this passage holds them together, otherwise the first word that matched.
    func words(for term: String) -> String {
        if text.localizedStandardContains(term) { return term }
        let characters = Array(snippet)
        return ranges.first.map { String(characters[$0]) } ?? term
    }

    /// The words of what someone typed, folded so that case and accents do not matter.
    static func needles(_ query: String) -> [String] {
        query.split { !$0.isLetter && !$0.isNumber }.map(fold)
    }

    private static func fold(_ word: Substring) -> String {
        word.utf8.allSatisfy { $0 < 128 } ? word.lowercased()
            : word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// The first line of `text` holding a word that starts with one of
    /// `needles`, trimmed to about `width` characters around it, with the
    /// matched ranges and that line's index. Without a match, the first line.
    static func excerpt(_ text: String, needles: [String], width: Int = 120) -> (text: String, ranges: [Range<Int>], line: Int) {
        var fallback: [Character]?
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let characters = Array(line)
            if fallback == nil { fallback = characters }
            var ranges = [Range<Int>](), start: Int?
            for position in 0...characters.count {
                let inside = position < characters.count && (characters[position].isLetter || characters[position].isNumber)
                if inside, start == nil { start = position }
                guard !inside, let from = start else { continue }
                start = nil
                let word = fold(line[line.index(line.startIndex, offsetBy: from)..<line.index(line.startIndex, offsetBy: position)])
                if let needle = needles.first(where: { word.hasPrefix($0) }) {
                    ranges.append(from..<min(position, from + max(needle.count, 1)))
                }
            }
            if !ranges.isEmpty { return trimmed(characters, ranges, width: width, line: index) }
        }
        return trimmed(fallback ?? [], [], width: width, line: 0)
    }

    private static func trimmed(_ line: [Character], _ ranges: [Range<Int>], width: Int,
                                line index: Int) -> (text: String, ranges: [Range<Int>], line: Int) {
        guard line.count > width else { return (String(line), ranges, index) }
        guard let first = ranges.first else { return (String(line.prefix(width)) + "…", [], index) }
        var from = max(0, min(first.lowerBound - width / 4, line.count - width))
        if from > 0, let space = line[from..<first.lowerBound].firstIndex(of: " ") { from = space + 1 }
        let to = min(line.count, from + width)
        let lead = from > 0 ? 1 : 0
        let kept = ranges.filter { $0.lowerBound >= from && $0.upperBound <= to }
            .map { ($0.lowerBound - from + lead)..<($0.upperBound - from + lead) }
        return ((lead == 1 ? "…" : "") + String(line[from..<to]) + (to < line.count ? "…" : ""), kept, index)
    }
}
