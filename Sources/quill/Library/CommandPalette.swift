import Foundation
import Observation

/// How well what was typed names a title: each typed word must start a
/// word of the title, sit inside one, or spell its initials.
enum TitleMatch {
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Higher is better; nil when a typed word matches nothing. An empty query matches everything equally.
    static func score(_ query: String, in title: String) -> Int? {
        score(needles(query), in: title)
    }

    /// The typed words, folded once so that many titles can be scored against them.
    static func needles(_ query: String) -> [Substring] {
        fold(query).split { !$0.isLetter && !$0.isNumber }
    }

    static func score(_ needles: [Substring], in title: String) -> Int? {
        guard !needles.isEmpty else { return 0 }
        let text = fold(title)
        let words = text.split { !$0.isLetter && !$0.isNumber }
        let initials = String(words.compactMap(\.first))
        var total = 0
        for (index, needle) in needles.enumerated() {
            if let word = words.firstIndex(where: { $0.hasPrefix(needle) }) {
                total += word == 0 && index == 0 ? 90 : 70
                if words[word].count == needle.count { total += 10 }
            } else if needles.count == 1, needle.count > 1, initials.hasPrefix(needle) {
                total += 60
            } else if needle.count > 1, text.contains(needle) {
                total += 40
            } else {
                return nil
            }
        }
        if text.hasPrefix(needles.joined(separator: " ")) { total += 25 }
        return total / needles.count * 100 - min(text.count, 99)
    }
}

/// Something the palette can do that is not opening a meeting.
struct PaletteAction {
    let id: String
    let title: String
    let symbol: String
    var shortcut = ""
    /// Extra words that should find this action.
    var keywords = ""
    var enabled: @MainActor () -> Bool = { true }
    let run: @MainActor () -> Void
}

struct PaletteItem: Identifiable, Equatable {
    enum Kind: Equatable { case action, meeting, mention }

    let id: String
    let kind: Kind
    let title: String
    var detail = ""
    var symbol = ""
    var shortcut = ""
    var meeting: URL?
    /// For a mention: the matching line and where the words fall in it.
    var hit: LibraryHit?
}

/// ⌘K: one field that runs actions and opens meetings, by title at once and
/// by what was said as soon as the search index answers.
@MainActor @Observable
final class CommandPalette {
    let library: MeetingLibrary
    @ObservationIgnored var actions: () -> [PaletteAction] = { [] }
    private(set) var isOpen = false
    private(set) var items: [PaletteItem] = []
    var highlighted = 0
    var query = "" {
        didSet { if query != oldValue { update() } }
    }
    @ObservationIgnored private var mentions: Task<Void, Never>?
    @ObservationIgnored private var available: [String: PaletteAction] = [:]

    init(library: MeetingLibrary) { self.library = library }

    func open() {
        query = ""
        isOpen = true
        update()
    }

    func close() {
        mentions?.cancel()
        isOpen = false
    }

    func toggle() { isOpen ? close() : open() }

    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        highlighted = (highlighted + delta + items.count) % items.count
    }

    /// Run the highlighted item, or the one given, and close.
    func run(_ item: PaletteItem? = nil) {
        guard let item = item ?? (items.indices.contains(highlighted) ? items[highlighted] : nil) else { return }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        close()
        switch item.kind {
        case .action: available[item.id]?.run()
        case .meeting: library.select(item.meeting)
        case .mention:
            // Opening a mention is opening a search result: the reader lands on the passage.
            library.query = term
            library.open(item.meeting, at: item.hit)
        }
    }

    private func update() {
        mentions?.cancel()
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = actions().filter { $0.enabled() }
        available = Dictionary(all.map { ("action.\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
        let needles = TitleMatch.needles(term)
        let commands = all.compactMap { action -> (PaletteItem, Int)? in
            guard let score = TitleMatch.score(needles, in: "\(action.title) \(action.keywords)") else { return nil }
            return (PaletteItem(id: "action.\(action.id)", kind: .action, title: action.title, symbol: action.symbol,
                                shortcut: action.shortcut), score)
        }
        // Score every title, but build rows (and format dates) only for the few that are shown.
        func row(_ meeting: LocalMeeting) -> PaletteItem {
            PaletteItem(id: "meeting.\(meeting.id.lastPathComponent)", kind: .meeting, title: meeting.title,
                        detail: "\(meeting.when(dated: true)) · \(meeting.length)",
                        symbol: meeting.pinned ? "pin" : "text.alignleft", meeting: meeting.id)
        }
        let live = library.live?.meeting.id
        // sorted(by:) is not stable; the offset keeps equal scores in their listed order (newest first).
        func best<T>(_ scored: [(T, Int)], _ limit: Int) -> [T] {
            scored.enumerated().sorted { $0.element.1 == $1.element.1 ? $0.offset < $1.offset : $0.element.1 > $1.element.1 }
                .prefix(limit).map(\.element.0)
        }
        if term.isEmpty {
            // Nothing typed: the most recent meetings, then everything that can be done.
            items = library.meetings.lazy.filter { $0.id != live }.prefix(5).map(row) + commands.map(\.0)
        } else {
            let meetings = library.meetings.compactMap { meeting -> (LocalMeeting, Int)? in
                guard meeting.id != live, let score = TitleMatch.score(needles, in: meeting.title) else { return nil }
                return (meeting, score)
            }
            let top = commands.map(\.1).max() ?? Int.min, named = meetings.map(\.1).max() ?? Int.min
            let first = best(commands, 6), second = best(meetings, 8).map(row)
            items = top >= named ? first + second : second + first
        }
        highlighted = 0
        guard term.count > 1 else { return }
        let listed = Set(items.compactMap(\.meeting))
        mentions = Task {
            let hits = await library.mentions(of: term, limit: 12)
            guard !Task.isCancelled, isOpen, query.trimmingCharacters(in: .whitespacesAndNewlines) == term else { return }
            items += hits.filter { !listed.contains($0.meeting.id) && $0.hit.kind != .title }.prefix(6).map {
                PaletteItem(id: "mention.\($0.meeting.id.lastPathComponent)", kind: .mention, title: $0.meeting.title,
                            detail: $0.hit.snippet, symbol: $0.hit.kind == .transcript ? "waveform" : "text.quote",
                            meeting: $0.meeting.id, hit: $0.hit)
            }
        }
    }
}
