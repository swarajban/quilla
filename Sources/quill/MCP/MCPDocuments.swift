import Foundation

struct MCPDocuments {
    let dir: URL
    let revision: UUID?

    private static let files = [
        "meta.json": 1 << 20, "consent.json": 1 << 16, "transcript.json": 32 << 20,
        "summary.json": 8 << 20, "summary.md": 8 << 20, "notes.md": 1 << 20,
        MeetingSidecar.user: 1 << 20, MeetingSidecar.context: 1 << 20, MeetingSidecar.insights: 1 << 20
    ]

    static func safe(in dir: URL) -> Bool {
        let base = dir.path + "/"
        for (name, limit) in files {
            var info = stat()
            guard lstat(base + name, &info) == 0 else {
                if errno == ENOENT && name != "meta.json" { continue }
                return false
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= limit else { return false }
            #if canImport(Darwin)
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return false }
            #endif
        }
        return true
    }

    var summary: String? { Transcript.currentSummary(in: dir, revision: revision) }

    var notes: String? {
        guard let data = MeetingSidecar.data("notes.md", in: dir, limit: 1 << 20),
              let value = String(data: data, encoding: .utf8),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    var transcript: String {
        guard let data = MeetingSidecar.data("transcript.json", in: dir, limit: 32 << 20),
              let value = try? JSONDecoder().decode(Transcript.self, from: data),
              value.recordingRevision == revision else { return "" }
        return value.summaryText
    }

    private struct Insights: Decodable {
        let recordingRevision: UUID?
        let action_items: [Action]?
        struct Action: Decodable {
            let text: String
            let owner: String?
            let due: String?
        }
    }

    var actions: [MCPObject] {
        guard let data = MeetingSidecar.data(MeetingSidecar.insights, in: dir, limit: 1 << 20),
              let item = try? JSONDecoder().decode(Insights.self, from: data),
              item.recordingRevision == revision, let actions = item.action_items else { return [] }
        return actions.compactMap { action in
            guard !action.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            var row: MCPObject = ["text": String(action.text.prefix(2000))]
            row["owner"] = action.owner.map { String($0.prefix(200)) }
            row["due"] = action.due.map { String($0.prefix(200)) }
            return row
        }
    }

    func excerpt(title: String, needles: [String]) -> String? {
        guard !needles.isEmpty else { return nil }
        var remaining = Set(needles)
        var snippet = Self.match(title, remaining: &remaining)
        if remaining.isEmpty { return snippet }
        for field in [\MCPDocuments.summary, \MCPDocuments.notes] {
            guard let text = self[keyPath: field] else { continue }
            if let match = Self.match(text, remaining: &remaining) { snippet = match }
            if remaining.isEmpty { return snippet }
        }
        if let match = Self.match(transcript, remaining: &remaining) { snippet = match }
        return remaining.isEmpty ? snippet : nil
    }

    private static func match(_ text: String, remaining: inout Set<String>) -> String? {
        if text.utf8.allSatisfy({ $0 < 128 }) {
            let lowercase = text.lowercased()
            guard remaining.contains(where: { lowercase.contains($0) }) else { return nil }
        }
        var result: String?
        for line in text.split(separator: "\n") {
            for word in LibraryHit.needles(String(line)) {
                let hits = remaining.filter { word.hasPrefix($0) }
                if hits.isEmpty { continue }
                if result == nil { result = LibraryHit.excerpt(String(line), needles: Array(hits)).text }
                remaining.subtract(hits)
                if remaining.isEmpty { return result }
            }
        }
        return result
    }
}
