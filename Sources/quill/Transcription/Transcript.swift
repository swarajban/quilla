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
        /// True when this microphone segment very probably only repeats what
        /// the other side said through the speakers. A hint for display: the
        /// text is kept, and absent means no such finding.
        var echo: Bool?
    }

    let engine: String
    let model: String
    let created_at: String
    var segments: [Segment]
    var meetTrackCount: Int?
    var originalWrite: Date?
    var recordingRevision: UUID?
    var completedFiles: [String]?
    var unreadableTracks: [String]?

    var partialNotice: String? {
        guard let unreadableTracks, !unreadableTracks.isEmpty else { return nil }
        let sides = unreadableTracks.map { $0.hasPrefix("mic.") ? "microphone" : "system audio" }
        return "Incomplete transcript: missing audio from the \(sides.joined(separator: " and "))."
    }

    var voiceCount: Int { segments.compactMap(\.voice).max() ?? 0 }

    static func remote(_ voice: Int?) -> String {
        voice.map { "Speaker \($0)" } ?? "Remote"
    }

    static func read(_ dir: URL, file: String = "transcript.json") throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: dir.appendingPathComponent(file)))
    }

    /// Write transcript.json and render transcript.md. Both writes are atomic
    /// (temp file + rename), so a partially written transcript never exists on
    /// disk. The JSON revision is the publication marker.
    func write(to dir: URL, replacing: Bool = true) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(self)
        let markdown = dir.appendingPathComponent("transcript.md")
        let previous = try? Data(contentsOf: markdown)
        let options: Data.WritingOptions = replacing ? .atomic : .withoutOverwriting
        try Data(rendered(title: dir.lastPathComponent).utf8).write(to: markdown, options: options)
        do {
            try json.write(to: dir.appendingPathComponent("transcript.json"), options: options)
        } catch {
            if let previous {
                try? previous.write(to: markdown, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: markdown)
            }
            throw error
        }
    }

    static func currentSummary(in dir: URL, revision: UUID?) -> String? {
        let url = dir.appendingPathComponent("summary.md")
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        if let revision {
            struct Summary: Decodable { let recordingRevision: UUID; let summary: String }
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("summary.json")),
                  let doc = try? JSONDecoder().decode(Summary.self, from: data),
                  doc.recordingRevision == revision, doc.summary == text else { return nil }
        }
        return text
    }

    private func rendered(title: String) -> String {
        var lines = ["# \(title)", "", "engine: \(engine) (\(model))", ""]
        if let partialNotice { lines += ["> \(partialNotice)", ""] }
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
