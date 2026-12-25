import AppKit
import Observation

extension AskEnvironment {
    /// Settings as they are now. Ask has no provider or key of its own: it
    /// uses the summary provider, or nothing.
    static let live = AskEnvironment(
        state: {
            let destination = Config.summaryDestination()
            guard destination != .disabled else { return .off }
            guard Config.apiKey(destination.rawValue) != nil else { return .missingKey(destination) }
            return .ready(destination, model: Config.summaryModelResolved(for: destination))
        },
        answerer: { destination, model in
            Config.apiKey(destination.rawValue).map { AskProvider(destination: destination, model: model, apiKey: $0) }
        })
}

/// Ask's own read-only handle on the library's search index. A handle only
/// knows whether the index held anything when it was opened, so an empty one
/// is opened again on the next question until the library has filled it.
private actor AskRanking {
    private let location: URL?
    private var index: LibraryIndex?

    init(location: URL?) { self.location = location }

    func folders(_ words: String, passages: Int) async -> [String]? {
        if let current = index, await current.populated {} else { index = LibraryIndex(at: location) }
        guard let index, await index.populated,
              let hits = try? await index.passages(words, in: nil, any: true, limit: passages) else { return nil }
        var seen = Set<String>()
        return hits.map(\.folder).filter { seen.insert($0).inserted }
    }
}

/// The Ask panel's state for one library window: whether it is open, what
/// it is about, the conversations it has loaded, and where a clicked
/// citation should take the reader.
@MainActor @Observable
final class AskCenter {
    enum Scope: String, CaseIterable, Identifiable {
        case meeting = "This meeting"
        case library = "All meetings"

        var id: Self { self }
    }

    private static let centers = NSMapTable<MeetingLibrary, AskCenter>.weakToStrongObjects()

    /// One center per library, created on first use and released with it.
    static func shared(for library: MeetingLibrary) -> AskCenter {
        if let center = centers.object(forKey: library) { return center }
        let center = AskCenter(library: library)
        centers.setObject(center, forKey: library)
        return center
    }

    var visible = false
    var scope = Scope.meeting
    /// Set to move keyboard focus to the composer.
    var focus = false
    private(set) var jump: AskJump?

    @ObservationIgnored private weak var library: MeetingLibrary?
    @ObservationIgnored var environment = AskEnvironment.live
    /// The library-wide conversation lives beside the app's settings, never in a meeting folder.
    @ObservationIgnored var libraryStore = AskStore(
        url: Config.path.deletingLastPathComponent().appendingPathComponent("ask/library.json"), privately: true)
    /// Where the library-wide consent for older meetings is read and set:
    /// MeetingPolicy's store, replaceable so a test keeps its own.
    @ObservationIgnored var olderMeetings: (get: @Sendable () -> String?, set: @Sendable (String?) -> Void) = (
        { MeetingPolicy.olderMeetingsProvider }, { MeetingPolicy.olderMeetingsProvider = $0 })
    /// The panel is drawn over the reader (a narrow window), so following a citation closes it.
    @ObservationIgnored var covering = false
    @ObservationIgnored private var threads = [URL: AskThread]()
    @ObservationIgnored private var recent = [URL]()
    @ObservationIgnored private var everything: AskThread?
    @ObservationIgnored private var landing: Task<Void, Never>?

    private init(library: MeetingLibrary) {
        self.library = library
        environment.writable = { [weak library] in library?.readOnly != true }
    }

    func toggle() {
        if visible { visible = false } else { show() }
    }

    func show(_ scope: Scope? = nil) {
        if let scope { self.scope = scope }
        visible = true
        focus = true
    }

    /// The title a prompt may carry. A calendar event's title stays on this Mac.
    nonisolated static func promptTitle(_ meeting: LocalMeeting) -> String {
        meeting.named?.source == .calendar
            ? MeetingTitle.fallback(folder: meeting.id.lastPathComponent, started: meeting.started).text : meeting.title
    }

    /// The conversation about one meeting. A few are kept, so an answer
    /// still streaming finishes and saves after the user looks elsewhere.
    func thread(for meeting: LocalMeeting) -> AskThread {
        if let thread = threads[meeting.id] { return thread }
        let scope = AskMeetingScope(dir: meeting.id, title: Self.promptTitle(meeting), started: meeting.started)
        let thread = AskThread(scope: scope, environment: environment)
        threads[meeting.id] = thread
        recent.append(meeting.id)
        while recent.count > 6, let old = recent.first(where: { threads[$0]?.busy != true }) {
            threads[old] = nil
            recent.removeAll { $0 == old }
        }
        return thread
    }

    func libraryThread() -> AskThread {
        if let everything { return everything }
        var scope = AskLibraryScope(store: libraryStore, entries: { [weak library] in
            let meetings = await MainActor.run { library?.meetings ?? [] }
            return meetings.filter { !$0.interrupted }.map {
                AskLibraryScope.Entry(dir: $0.id, title: $0.title, promptTitle: AskCenter.promptTitle($0), started: $0.started)
            }
        })
        scope.older = olderMeetings.get
        scope.setOlder = olderMeetings.set
        // The library's search index (a local cache the library window keeps
        // up to date) picks the meetings worth reading; without it, or
        // before it has anything, every allowed meeting is read instead.
        if let root = library?.root {
            let ranking = AskRanking(location: LibraryIndex.location(for: root))
            scope.ranked = { words, passages in await ranking.folders(words, passages: passages) }
        }
        let thread = AskThread(scope: scope, environment: environment)
        everything = thread
        return thread
    }

    /// Follow a citation: open its meeting, show the transcript and mark the turn.
    func open(_ ref: AskRef, startMs: Int, sources: [AskChat.Source], from meeting: URL?) {
        guard let library else { return }
        let dir: URL
        if ref.meeting == 0 {
            guard let meeting else { return }
            dir = meeting
        } else {
            guard let source = sources.first(where: { $0.number == ref.meeting }) else { return }
            dir = library.root.appendingPathComponent(source.folder, isDirectory: true)
        }
        guard library.meetings.contains(where: { $0.id == dir }) else { return }
        if library.selection != dir { library.select(dir) }
        library.find = ""
        library.showTranscript = ref.turn > 0
        landing?.cancel()
        landing = nil
        jump = ref.turn > 0 ? AskJump(meeting: dir, turn: ref.turn - 1, startMs: startMs) : nil
        if covering { visible = false }
    }

    /// The cited turn to mark in the transcript on screen, if that is the meeting it belongs to.
    func cited(in starts: () -> [Int]) -> Int? {
        guard let jump, jump.meeting == library?.selection else { return nil }
        return jump.index(in: starts())
    }

    /// The transcript has scrolled to the cited turn; keep it marked for a moment.
    func landed() {
        guard let jump, landing == nil else { return }
        landing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, !Task.isCancelled else { return }
            if self.jump == jump { self.jump = nil }
            self.landing = nil
        }
    }
}
