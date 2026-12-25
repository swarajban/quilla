import Foundation

/// One meeting's text as Ask sees it: what would be sent, nothing else.
struct AskMaterial: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
        let speaker: String
        let start_ms: Int
        let text: String
    }

    var folder: String
    var title: String
    var started: Date
    var when = ""
    var summary = ""
    var notes = ""
    var turns: [Turn] = []

    var isEmpty: Bool { turns.isEmpty && summary.isEmpty && notes.isEmpty }

    /// Read a meeting folder. Only the current revision's summary counts, the
    /// same rule the reader uses, and nothing is ever written.
    static func load(_ dir: URL, title: String, started: Date, meta: AskMeta? = nil) -> AskMaterial {
        var material = AskMaterial(folder: dir.lastPathComponent, title: title, started: started,
                                   when: started.formatted(date: .complete, time: .shortened))
        let transcript = AskFile.data("transcript.json", in: dir, limit: 64 << 20)
            .flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) }
        let revision = transcript?.recordingRevision ?? (meta ?? AskMeta.read(in: dir))?.revision
        material.summary = Transcript.currentSummary(in: dir, revision: revision)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        material.notes = AskFile.data("notes.md", in: dir).flatMap { String(data: $0, encoding: .utf8) }.map(notes) ?? ""
        material.turns = (transcript?.segments ?? []).map {
            Turn(speaker: label($0.speaker), start_ms: $0.start_ms, text: $0.text)
        }
        return material
    }

    static func label(_ speaker: String) -> String {
        switch speaker {
        case "me": "Me"
        case "them": "Them"
        default: speaker
        }
    }

    /// notes.md as prompt text: a line's trailing `<!-- 12:34 -->` stamp (the
    /// meeting time it was written at) moves to the front as `[12:34]`. Lines
    /// inside fenced code are left exactly as written.
    static func notes(_ file: String) -> String {
        var fenced = false
        let lines = file.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fenced.toggle()
                return line
            }
            guard !fenced, line.hasSuffix(" -->"), let open = line.range(of: "<!-- ", options: .backwards) else { return line }
            let clock = line[open.upperBound...].dropLast(4)
            let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
            guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isNumber) })
            else { return line }
            var text = line[..<open.lowerBound]
            if text.hasSuffix(" ") { text = text.dropLast() }
            return "[\(clock)] \(text)"
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A conservative size estimate. Real tokenizers average about four bytes
/// per token in English; three keeps a comfortable margin without one.
enum AskBudget {
    /// The whole transcript is sent when it fits this; longer meetings send
    /// the most relevant parts.
    static let meeting = 60_000
    static let library = 16_000
    static let history = 6_000
    static let answer = 4_096

    static func tokens(_ text: String) -> Int { (text.utf8.count + 2) / 3 }
}
