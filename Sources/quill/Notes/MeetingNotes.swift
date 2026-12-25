import Foundation

/// The user's own notes for one meeting: plain Markdown in `notes.md` beside
/// the recording. Each line written while the meeting was being recorded ends
/// with a trailing HTML comment holding the meeting time it was started at
/// (`- Rain plan <!-- 12:34 -->`), on the same clock as the transcript's
/// `start_ms`. Rendered Markdown hides the comment, so the file stays readable
/// anywhere. Lines inside fenced code blocks are left exactly as written.
struct MeetingNotes: Equatable, Sendable {
    struct Line: Equatable, Sendable {
        var text: String
        /// Seconds since the meeting started; nil for lines written afterwards.
        var at: Int?

        var isBlank: Bool { text.allSatisfy(\.isWhitespace) }
    }

    static let fileName = "notes.md"
    static let limit = 1_000_000

    var lines: [Line]

    init(lines: [Line] = [Line(text: "")]) {
        self.lines = lines
    }

    /// Parse the contents of notes.md.
    init(file: String) {
        var raw = Self.split(file)
        if raw.count > 1, raw.last == "" { raw.removeLast() }
        lines = zip(raw, Self.prose(raw)).map { line, prose in
            guard prose, let stamp = Self.stamp(in: line) else { return Line(text: line) }
            return stamp
        }
    }

    /// What is written to notes.md.
    var file: String {
        guard !isEmpty else { return "" }
        return zip(lines, Self.prose(lines.map(\.text))).map { line, prose in
            guard prose, !line.isBlank, let at = line.at else { return line.text }
            return "\(line.text) <!-- \(Self.clock(at)) -->"
        }.joined(separator: "\n") + "\n"
    }

    /// The Markdown the user sees and edits, without stamps.
    var text: String { lines.map(\.text).joined(separator: "\n") }

    var isEmpty: Bool { lines.allSatisfy(\.isBlank) }

    /// Notes for a summary prompt: `[12:34] line` where the time is known.
    var prompt: String {
        lines.map { line in line.at.map { "[\(Self.clock($0))] \(line.text)" } ?? line.text }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Carry stamps across an edit. Lines that did not change keep theirs, a
    /// line that gains content for the first time is stamped `seconds`, an
    /// edited line keeps the time it was started, and blank lines have none.
    mutating func update(text: String, at seconds: Int?) {
        let new = Self.split(text)
        let old = lines
        let shared = min(old.count, new.count)
        var head = 0
        while head < shared, old[head].text == new[head] { head += 1 }
        var tail = 0
        while tail < shared - head, old[old.count - 1 - tail].text == new[new.count - 1 - tail] { tail += 1 }
        let before = Array(old[head..<(old.count - tail)])
        let after = Array(new[head..<(new.count - tail)])
        var removed = Set<Int>(), inserted = Set<Int>()
        if before.count * after.count <= 1_000_000 {
            for change in after.difference(from: before.map(\.text)) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
        } else {
            removed = Set(before.indices)
            inserted = Set(after.indices)
        }
        var result = Array(old[..<head])
        var next = 0
        for (offset, text) in after.enumerated() {
            guard inserted.contains(offset) else {
                while removed.contains(next) { next += 1 }
                result.append(before[next])
                next += 1
                continue
            }
            var line = Line(text: text)
            var previous: Line?
            if next < before.count, removed.contains(next) {
                previous = before[next]
                next += 1
            }
            if !line.isBlank { line.at = previous.map { $0.isBlank ? seconds : $0.at } ?? seconds }
            result.append(line)
        }
        lines = result + old[(old.count - tail)...]
    }

    static func read(in dir: URL) -> MeetingNotes? {
        guard case .notes(let notes, _) = load(in: dir), !notes.isEmpty else { return nil }
        return notes
    }

    enum Loaded {
        case missing
        case notes(MeetingNotes, Data)
        case unreadable
    }

    /// notes.md must be a regular file of a sane size; anything else is left
    /// alone and reported as unreadable so it is never overwritten.
    static func load(in dir: URL) -> Loaded {
        let url = dir.appendingPathComponent(fileName)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size <= limit,
              let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8)
        else { return .unreadable }
        return .notes(MeetingNotes(file: text), data)
    }

    static func clock(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? "\(h):\(m < 10 ? "0" : "")\(m):\(s < 10 ? "0" : "")\(s)" : "\(m):\(s < 10 ? "0" : "")\(s)"
    }

    /// What Return should do at the end of `line`: continue a list with the
    /// next marker, or end the list when the item is empty.
    enum Continuation: Equatable {
        case next(String)
        case end
    }

    static func continuation(after line: String) -> Continuation? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        var rest = line[indent.endIndex...]
        var marker: String
        if let bullet = rest.first, "-*+".contains(bullet), rest.dropFirst().first == " " {
            marker = "\(bullet) "
            rest = rest.dropFirst(2)
            if rest.hasPrefix("[ ] ") || rest.lowercased().hasPrefix("[x] ") {
                marker += "[ ] "
                rest = rest.dropFirst(4)
            }
        } else {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            let after = rest[digits.endIndex...]
            guard let number = Int(digits), digits.count <= 9, let delimiter = after.first, ".)".contains(delimiter),
                  after.dropFirst().first == " " else { return nil }
            marker = "\(number + 1)\(delimiter) "
            rest = after.dropFirst(2)
        }
        return rest.allSatisfy(\.isWhitespace) ? .end : .next(indent + marker)
    }

    private static func split(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }

    /// False for fence lines and everything inside a fenced code block.
    private static func prose(_ lines: [String]) -> [Bool] {
        var fence: (mark: Character, count: Int)?
        return lines.map { line in
            let body = line.drop { $0 == " " }
            guard let mark = body.first, mark == "`" || mark == "~" else { return fence == nil }
            let run = body.prefix { $0 == mark }
            let rest = body[run.endIndex...]
            if let open = fence {
                if mark == open.mark, run.count >= open.count, rest.allSatisfy(\.isWhitespace) { fence = nil }
                return false
            }
            guard run.count >= 3, mark == "~" || !rest.contains("`") else { return true }
            fence = (mark, run.count)
            return false
        }
    }

    private static func stamp(in line: String) -> Line? {
        guard line.hasSuffix(" -->"), let open = line.range(of: "<!-- ", options: .backwards) else { return nil }
        let parts = line[open.upperBound...].dropLast(4).split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              parts.last?.count == 2, parts.dropFirst().allSatisfy({ $0.count <= 2 }), parts[0].count <= 6,
              parts.dropFirst().allSatisfy({ Int($0)! < 60 }) else { return nil }
        let seconds = parts.reduce(0) { $0 * 60 + Int($1)! }
        var text = line[..<open.lowerBound]
        guard text.hasSuffix(" ") else { return nil }
        text = text.dropLast()
        // Only what this app writes is a stamp: a comment of the user's own
        // that merely looks like a time stays part of their text.
        let result = Line(text: String(text), at: seconds)
        guard !result.isBlank, line[open.upperBound...].dropLast(4) == clock(seconds) else { return nil }
        return result
    }
}
