import Foundation

/// One meeting written out for somewhere else: a Markdown file, rich text or
/// a PDF. Building it only reads what the reader already shows.
struct MeetingExport: Equatable, Sendable {
    var title: String
    var started: Date
    /// How long it ran, as the reader shows it ("34 min").
    var length: String?
    /// The summary's Markdown, or empty.
    var summary: String
    var segments: [Transcript.Segment]

    var isEmpty: Bool { summary.isEmpty && segments.isEmpty }

    /// The line under the title: when it happened and how long it ran.
    var dateline: String {
        [started.formatted(date: .complete, time: .shortened), length].compactMap { $0 }.joined(separator: " · ")
    }

    /// A name for the exported file, without an extension: the day, then the title.
    var fileName: String {
        let day = started.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash))
        let name = title.unicodeScalars.map { scalar -> Character in
            let hidden = scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format
            return hidden || "/:\\".unicodeScalars.contains(scalar) || scalar.properties.isWhitespace ? " " : Character(scalar)
        }
        let words = String(name).split(separator: " ").joined(separator: " ")
        // File systems allow 255 bytes for a name; leave room for the extension and a duplicate counter.
        var result = String("\(day) \(words)".prefix(120))
        while result.utf8.count > 200 { result.removeLast() }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// The whole meeting as one Markdown document.
    var markdown: String {
        var parts = ["# \(title)", dateline]
        if !summary.isEmpty {
            let headed = summary.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#")
            let honest = Self.honest(summary)
            parts.append(headed ? honest : "## Summary\n\n\(honest)")
        }
        if !segments.isEmpty { parts.append("## Transcript\n\n\(Self.markdown(turns: segments))") }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n\n") + "\n"
    }

    /// Turns the way transcript.md writes them, with the names the reader shows.
    static func markdown(turns: [Transcript.Segment]) -> String {
        turns.map { turn in
            // One line per turn, so nothing said in a meeting can start a line and pass for a heading or a list.
            let said = turn.text.split(whereSeparator: \.isNewline).joined(separator: " ")
            return "**[\(Transcript.clock(turn.start_ms))] \(turn.displayName):** \(said)"
        }.joined(separator: "\n\n")
    }

    private static let link = try? NSRegularExpression(pattern: #"!?\[([^\[\]]*+)\]\(\s*+([^()\s]*+)(?:\s[^()]*+)?\)"#)

    /// Markdown whose links cannot mislead once the file leaves Quilla:
    /// `[words](address)` becomes "words (address)", outside code fences.
    static func honest(_ markdown: String) -> String {
        guard let link else { return markdown }
        var fenced = false
        return markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let line = String(line)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fenced.toggle()
                return line
            }
            guard !fenced, line.contains("](") else { return line }
            let whole = NSRange(line.startIndex..., in: line)
            let shown = link.stringByReplacingMatches(in: line, range: whole, withTemplate: "$1 ($2)")
            return shown.replacingOccurrences(of: " ()", with: "")
        }.joined(separator: "\n")
    }
}
