import Foundation

/// Canonical transcript. Property names are the JSON schema — this struct
/// exists to be serialized.
struct Transcript: Codable, Equatable {
    struct Segment: Codable, Equatable {
        var speaker: String
        let start_ms: Int
        let end_ms: Int
        let text: String
        var voice: Int?
        var individual: Bool?
    }

    let engine: String
    let model: String
    let created_at: String
    var segments: [Segment]
    var meetTrackCount: Int?
    var originalWrite: Date?

    var voiceCount: Int { segments.compactMap(\.voice).max() ?? 0 }

    static func remote(_ voice: Int?) -> String {
        voice.map { "Speaker \($0)" } ?? "Remote"
    }

    static func read(_ dir: URL, file: String = "transcript.json") throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: dir.appendingPathComponent(file)))
    }

    /// Write transcript.json and render transcript.md. Both writes are atomic
    /// (temp file + rename), so a partially written transcript never exists on
    /// disk — resumePending treats presence of transcript.json as "done".
    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try Data(rendered(title: dir.lastPathComponent).utf8)
            .write(to: dir.appendingPathComponent("transcript.md"), options: .atomic)
        try encoder.encode(self)
            .write(to: dir.appendingPathComponent("transcript.json"), options: .atomic)
    }

    private func rendered(title: String) -> String {
        var lines = ["# \(title)", "", "engine: \(engine) (\(model))", ""]
        for seg in segments {
            lines.append("**[\(Self.clock(seg.start_ms))] \(seg.speaker):** \(seg.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Plain speaker-tagged text for the summarizer prompt — same content as
    /// the markdown render without the markup, which would just cost tokens.
    var summaryText: String {
        segments.map { "[\(Self.clock($0.start_ms))] \($0.speaker): \($0.text)" }
            .joined(separator: "\n")
    }

    static func clock(_ ms: Int) -> String {
        let total = ms / 1000
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
