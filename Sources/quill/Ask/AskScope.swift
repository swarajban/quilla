import Foundation

/// What a question would send, worked out locally before anything leaves.
struct AskDisclosure: Equatable, Sendable {
    /// Meetings whose text would be sent, and the titles to show for them.
    var sources = [AskChat.Source]()
    /// Meetings that were allowed and searched.
    var searched = 0
    /// Meetings the meeting policy refused, counted by a short reason.
    var excluded = [String: Int]()
    /// Meetings recorded before policies were pinned and not included.
    var older = 0
    var turnsSent = 0
    var turnsTotal = 0

    /// What a library question is about to send, for the confirmation.
    func headline(provider: SummaryDestination) -> String {
        "Excerpts from \(sources.count) \(sources.count == 1 ? "meeting" : "meetings") will be sent to \(provider.askName)."
    }

    /// What was searched and what was left out, in a sentence or three.
    var detail: String {
        var parts = ["Searched \(searched) \(searched == 1 ? "meeting" : "meetings") on this Mac."]
        if !excluded.isEmpty { parts.append("Left out: \(exclusions).") }
        if older > 0 {
            parts.append("\(older) older \(older == 1 ? "meeting" : "meetings") recorded before Quilla saved a text policy \(older == 1 ? "is" : "are") not searched.")
        }
        return parts.joined(separator: " ")
    }

    /// "2 recorded with transcription off, 1 recorded with summaries off".
    var exclusions: String {
        excluded.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { "\($0.value) \($0.key)" }.joined(separator: ", ")
    }
}

struct AskPrepared: Sendable {
    enum Outcome: Equatable, Sendable {
        case send(AskPacket)
        case blocked(MeetingPolicy.Decision)
        /// Nothing to send; the text says why. Nothing leaves this Mac.
        case nothing(String)
    }

    var outcome: Outcome
    var disclosure = AskDisclosure()
    /// Library: the meeting numbering after this question.
    var meetings: [String]?
}

/// What a conversation is about: one meeting, or the whole library.
protocol AskScope: Sendable {
    var store: AskStore { get }
    /// The user confirms what will be sent before a conversation's first question goes out.
    var confirms: Bool { get }
    /// Whether this scope's meeting text may go to `provider`: MeetingPolicy's decision.
    func access(provider: SummaryDestination) -> MeetingPolicy.Decision
    /// Local only: reads files, never the network.
    func prepare(_ question: String, chat: AskChat, provider: SummaryDestination) async -> AskPrepared
    /// The provider allowed to read meetings recorded before policies were
    /// pinned, across the library (`MeetingPolicy.olderMeetingsProvider`).
    var olderMeetings: String? { get nonmutating set }
}

extension AskScope {
    var olderMeetings: String? {
        get { nil }
        nonmutating set {}
    }
}

struct AskMeetingScope: AskScope {
    let dir: URL
    /// The title used in the prompt; the caller keeps calendar titles out of it.
    let title: String
    let started: Date

    var store: AskStore { .meeting(dir) }
    var confirms: Bool { false }

    func access(provider: SummaryDestination) -> MeetingPolicy.Decision {
        MeetingPolicy.decide(.text, for: dir, provider: provider.rawValue)
    }

    func prepare(_ question: String, chat: AskChat, provider: SummaryDestination) async -> AskPrepared {
        let decision = access(provider: provider)
        guard decision.isAllowed else { return AskPrepared(outcome: .blocked(decision)) }
        let material = AskMaterial.load(dir, title: title, started: started)
        guard !material.isEmpty else {
            return AskPrepared(outcome: .nothing("This meeting has no transcript, summary or notes to ask about yet."))
        }
        let packet = AskPrompt.packet(question: question, meeting: material, history: chat.history(for: provider))
        return AskPrepared(outcome: .send(packet), disclosure: AskDisclosure(
            searched: 1, turnsSent: packet.turnsSent, turnsTotal: packet.turnsTotal))
    }
}

struct AskLibraryScope: AskScope {
    struct Entry: Equatable, Sendable {
        let dir: URL
        /// Shown locally in sources.
        let title: String
        /// Used in the prompt.
        let promptTitle: String
        let started: Date
    }

    let store: AskStore
    let entries: @Sendable () async -> [Entry]
    var now: @Sendable () -> Date = { Date() }
    var corpus = AskCorpus()
    /// Where the library-wide consent for older meetings is kept. It is
    /// MeetingPolicy's, reached through these two so tests need not share
    /// one process-wide default.
    var older: @Sendable () -> String? = { MeetingPolicy.olderMeetingsProvider }
    var setOlder: @Sendable (String?) -> Void = { MeetingPolicy.olderMeetingsProvider = $0 }

    var olderMeetings: String? {
        get { older() }
        nonmutating set { setOlder(newValue) }
    }

    /// The library's own full-text index, when there is one: folder names of
    /// the meetings that best match some words, best first, or nil when it
    /// cannot answer. With it a question reads only the meetings that might
    /// hold the answer instead of every transcript.
    var ranked: (@Sendable (_ words: String, _ passages: Int) async -> [String]?)?

    /// Libraries up to this size are simply read whole.
    static let small = 40
    /// How many of the index's best meetings are read and ranked precisely.
    static let shortlist = 24

    var confirms: Bool { true }

    func access(provider: SummaryDestination) -> MeetingPolicy.Decision { .allowed(pinned: true) }

    func prepare(_ question: String, chat: AskChat, provider: SummaryDestination) async -> AskPrepared {
        var disclosure = AskDisclosure()
        var allowed = [Entry]()
        let everyOlder = older() == provider.rawValue
        for entry in await entries() {
            // Each meeting is MeetingPolicy's call. One that still needs the
            // person's consent joins only under the library-wide consent for
            // older meetings, given for this same provider.
            switch MeetingPolicy.decide(.text, for: entry.dir, provider: provider.rawValue) {
            case .allowed: allowed.append(entry)
            case .needsConsent: if everyOlder { allowed.append(entry) } else { disclosure.older += 1 }
            case .refused(let refusal): disclosure.excluded[refusal.counted, default: 0] += 1
            }
        }
        disclosure.searched = allowed.count
        let titles = Dictionary(allowed.map { ($0.dir.lastPathComponent, $0.title) }) { first, _ in first }
        guard !allowed.isEmpty else {
            let why = disclosure.older > 0
                ? "None of your meetings can be searched yet. Older meetings are left out until you include them."
                : "There are no meetings Ask may search."
            return AskPrepared(outcome: .nothing(why), disclosure: disclosure)
        }
        let window = AskWindow.range(in: question, now: now())
        let history = chat.history(for: provider)
        if let ranked, allowed.count > Self.small {
            let words = AskText.keywords(([question] + history.suffix(1).map(\.question)).joined(separator: " "))
            let limit = 600
            if let folders = await ranked(words, limit) {
                var keep = Set<String>()
                let eligible = Set(allowed.filter { window?.contains($0.started) ?? true }.map(\.dir.lastPathComponent))
                for folder in folders where keep.count < Self.shortlist && eligible.contains(folder) { keep.insert(folder) }
                if keep.isEmpty && folders.count == limit {
                    keep = eligible
                } else if window != nil {
                    // A question about a time, not a topic, still looks at that time's newest meetings.
                    let newest = allowed.filter { eligible.contains($0.dir.lastPathComponent) }
                        .sorted { $0.started > $1.started }.prefix(8)
                    keep.formUnion(newest.map(\.dir.lastPathComponent))
                }
                let chosen = allowed.indices.filter { keep.contains(allowed[$0].dir.lastPathComponent) }
                allowed = chosen.map { allowed[$0] }
            }
        }
        let (pool, index) = await corpus.load(allowed)
        guard !Task.isCancelled else { return AskPrepared(outcome: .nothing(""), disclosure: disclosure) }
        var registry = chat.meetings ?? []
        guard let packet = AskPrompt.packet(
            question: question, pool: pool, index: index, registry: &registry, history: history, window: window)
        else {
            return AskPrepared(outcome: .nothing("Nothing in your meetings matched that question, so nothing was sent. Try naming a person, project or topic."),
                               disclosure: disclosure)
        }
        disclosure.sources = packet.meetings.map {
            let folder = registry[$0 - 1]
            return AskChat.Source(number: $0, folder: folder, title: titles[folder] ?? folder)
        }
        disclosure.turnsSent = packet.turnsSent
        disclosure.turnsTotal = packet.turnsTotal
        return AskPrepared(outcome: .send(packet), disclosure: disclosure, meetings: registry)
    }
}

/// Meeting text and its search index, kept between questions so only the
/// first one pays to read the library. A meeting is re-read when its
/// transcript, summary or notes change on disk.
actor AskCorpus {
    private struct Stamp: Equatable {
        var title: String
        var files: [Date?]
    }

    private var cache = [URL: (stamp: Stamp, material: AskMaterial)]()
    private var built: (folders: [String], stamps: [Stamp], index: AskIndex)?

    func load(_ entries: [AskLibraryScope.Entry]) async -> (pool: [AskMaterial], index: AskIndex) {
        let stamps = entries.map { entry in
            Stamp(title: entry.promptTitle, files: ["transcript.json", "summary.md", "summary.json", "notes.md"].map {
                (try? entry.dir.appendingPathComponent($0).resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
            })
        }
        let stale = entries.indices.filter { cache[entries[$0].dir]?.stamp != stamps[$0] }
        // Reading and decoding transcripts is the slow part of a first
        // question, so changed meetings are read a few at a time in parallel.
        let fresh = await withTaskGroup(of: (Int, AskMaterial).self) { group in
            var loaded = [Int: AskMaterial]()
            var next = stale.makeIterator()
            func add() {
                guard let index = next.next() else { return }
                let entry = entries[index]
                group.addTask {
                    // Stopping the question stops the reading; what was read so far is kept.
                    guard !Task.isCancelled else { return (index, AskMaterial(folder: "", title: "", started: entry.started)) }
                    return (index, AskMaterial.load(entry.dir, title: entry.promptTitle, started: entry.started))
                }
            }
            for _ in 0..<min(6, stale.count) { add() }
            for await (index, material) in group {
                loaded[index] = material
                add()
            }
            return loaded
        }
        guard !Task.isCancelled else { return ([], AskIndex([])) }
        for (index, material) in fresh { cache[entries[index].dir] = (stamps[index], material) }
        let pool = entries.compactMap { cache[$0.dir]?.material }
        let folders = pool.map(\.folder)
        if let built, built.folders == folders, built.stamps == stamps { return (pool, built.index) }
        let index = AskIndex(pool)
        built = (folders, stamps, index)
        if cache.count > 96 {
            let current = Set(entries.map(\.dir))
            cache = cache.filter { current.contains($0.key) }
        }
        return (pool, index)
    }
}
