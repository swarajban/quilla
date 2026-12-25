import Foundation
import Observation

enum LibrarySource: String, Codable, Sendable {
    case mac, ios
    var name: String { self == .ios ? "iPhone" : "Mac" }
}

struct LibrarySearch: Equatable, Sendable {
    var query = ""
    var source: LibrarySource?
}

struct LibraryEntry: Identifiable, Decodable, Sendable, Hashable {
    let id: UUID
    let title: String
    let source: LibrarySource
    let startedAt: Date
    let durationMs: Int
    let excerpt: String?
}

struct LibraryPage: Decodable, Sendable {
    let meetings: [LibraryEntry]
    let nextOffset: Int?
}

struct SavedMeeting: Decodable, Sendable {
    struct Action: Decodable, Sendable {
        let text: String
        let owner: String?
        let due: String?
    }

    let entry: LibraryEntry
    let transcript: String
    let summary: String?
    let notes: String?
    let actionItems: [Action]
    let sections: [ReadingSection]

    private enum Keys: CodingKey { case transcript, summary, notes, actionItems }

    init(from decoder: Decoder) throws {
        entry = try LibraryEntry(from: decoder)
        let fields = try decoder.container(keyedBy: Keys.self)
        transcript = try fields.decode(String.self, forKey: .transcript)
        summary = try fields.decodeIfPresent(String.self, forKey: .summary)
        notes = try fields.decodeIfPresent(String.self, forKey: .notes)
        actionItems = try fields.decodeIfPresent([Action].self, forKey: .actionItems) ?? []
        var sections = [ReadingSection]()
        if let summary, !summary.isEmpty {
            sections.append(ReadingSection(title: "Summary", content: summary))
        }
        if !actionItems.isEmpty {
            let lines = actionItems.map { item in
                let details = [item.owner, item.due].compactMap { $0 }.joined(separator: " · ")
                return "- " + item.text + (details.isEmpty ? "" : " — " + details)
            }
            sections.append(ReadingSection(title: "Action items", content: lines.joined(separator: "\n")))
        }
        if let notes, !notes.isEmpty {
            sections.append(ReadingSection(title: "Notes", content: notes))
        }
        sections.append(ReadingSection(title: "Transcript", content: transcript))
        self.sections = sections
    }
}

struct ReadingSection: Sendable {
    let title: String
    let content: String

    func lines(matching search: String) async -> [String] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = [String]()
        for line in content.split(whereSeparator: \.isNewline) {
            if Task.isCancelled { return [] }
            if query.isEmpty || line.localizedStandardContains(query) { lines.append(String(line)) }
        }
        return lines
    }
}

extension LibraryError {
    static func readHint(for error: Error, detail: Bool = false) -> String {
        switch error {
        case LibraryError.status(400): "Try a shorter search (up to 200 characters)."
        case LibraryError.status(403): "This device token can’t read meetings. Enable library read access on your server."
        case LibraryError.status(404) where detail: "This meeting is no longer available."
        case LibraryError.status(404): "Check the server address and update your server to support library browsing."
        case LibraryError.status(429), LibraryError.status(503): "The library is busy. Wait a moment before trying again."
        default: hint(for: error)
        }
    }
}

@MainActor @Observable
final class LibraryFeed {
    private(set) var entries = [LibraryEntry]()
    private(set) var search = LibrarySearch()
    private(set) var nextOffset: Int?
    private(set) var loading = false
    private(set) var error: String?
    private var requestID = UUID()

    func load(_ search: LibrarySearch, library: Library, more: Bool = false) async {
        if more && (loading || nextOffset == nil || search != self.search) { return }
        let id = UUID()
        requestID = id
        if self.search != search {
            entries = []
            nextOffset = nil
            self.search = search
        }
        loading = true
        error = nil
        defer { if id == requestID { loading = false } }
        do {
            let page = try await library.list(search, offset: more ? nextOffset ?? 0 : 0)
            guard requestID == id, !Task.isCancelled else { return }
            if !more { entries = [] }
            var seen = Set(entries.map(\.id))
            entries.append(contentsOf: page.meetings.filter { seen.insert($0.id).inserted })
            nextOffset = page.nextOffset
        } catch {
            guard requestID == id, !Task.isCancelled else { return }
            self.error = LibraryError.readHint(for: error)
        }
    }
}
