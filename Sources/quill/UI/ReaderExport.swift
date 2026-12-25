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
        let name = title.map { "/:\\".contains($0) || $0.isNewline ? " " : $0 }
        let words = String(name).split(separator: " ").joined(separator: " ")
        return String("\(day) \(words)".prefix(120)).trimmingCharacters(in: .whitespaces)
    }

    /// The whole meeting as one Markdown document.
    var markdown: String {
        var parts = ["# \(title)", dateline]
        if !summary.isEmpty {
            let headed = summary.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#")
            parts.append(headed ? summary : "## Summary\n\n\(summary)")
        }
        if !segments.isEmpty { parts.append("## Transcript\n\n\(Self.markdown(turns: segments))") }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n\n") + "\n"
    }

    /// Turns the way transcript.md writes them, with the names the reader shows.
    static func markdown(turns: [Transcript.Segment]) -> String {
        turns.map { "**[\(Transcript.clock($0.start_ms))] \($0.displayName):** \($0.text)" }.joined(separator: "\n\n")
    }
}
