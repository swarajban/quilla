import Foundation
import Observation

struct LocalMeeting: Identifiable, Equatable, Sendable {
    let id: URL
    let started: Date
    let duration: Int
    let meet: Bool
    var capture: CaptureMarker.State = .clear
    /// The title from user.json, context.json or insights.json, when one of them names this meeting.
    var named: MeetingTitle.Resolved?
    var pinned = false

    var interrupted: Bool { capture != .clear }

    var recoveryFiles: [URL] {
        guard case .interrupted(let marker) = capture else { return [id] }
        let files = [marker.mic, marker.system].map { id.appendingPathComponent($0) }.filter {
            guard let info = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink != true
        }
        return files.isEmpty ? [id] : files
    }

    var title: String {
        named?.text ?? MeetingTitle.fallback(folder: id.lastPathComponent, started: started).text
    }
    var renamed: Bool { named?.source == .user }

    var time: String { started.formatted(date: .omitted, time: .shortened) }
    var length: String {
        if interrupted { return "Interrupted" }
        let minutes = duration / 60
        if minutes == 0 { return "<1 min" }
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) hr" + (minutes % 60 == 0 ? "" : " \(minutes % 60) min")
    }

    private struct Metadata: Decodable {
        let started: Date
        let duration_seconds: Int
        let google_meet: Bool?
    }

    static func scan(_ root: URL) async throws -> [Self] {
        let dirs = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var result = [Self]()
        for dir in dirs {
            try Task.checkCancellation()
            guard MeetingSidecar.isFolder(dir) else { continue }
            let session = root.appendingPathComponent(dir.lastPathComponent, isDirectory: true)
            let capture = MeetingSidecar.missing("capture.json", in: dir) ? .clear : CaptureMarker.state(in: dir)
            var meeting: Self
            if let data = MeetingSidecar.data("meta.json", in: dir), let meta = try? decoder.decode(Metadata.self, from: data) {
                meeting = Self(id: session, started: meta.started, duration: meta.duration_seconds,
                               meet: meta.google_meet == true, capture: capture)
            } else if case .interrupted(let marker) = capture {
                meeting = Self(id: session, started: marker.started, duration: 0, meet: marker.meet, capture: capture)
            } else {
                continue
            }
            meeting.named = MeetingTitle.sidecar(in: dir)
            meeting.pinned = MeetingUserData.read(in: dir).pinned
            result.append(meeting)
        }
        return result.sorted {
            $0.started == $1.started ? $0.id.path > $1.id.path : $0.started > $1.started
        }
    }

    struct Document: Sendable {
        var summary = ""
        var transcript: Transcript?
        var previousRevision = false
        var hasTranscript: Bool { transcript?.segments.isEmpty == false }
    }

    static func document(_ dir: URL) async -> Document {
        let transcript = MeetingSidecar.data("transcript.json", in: dir).flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) }
        let revision = (try? SessionMeta.read(from: dir))?.revision
        let summary = Transcript.currentSummary(in: dir, revision: transcript?.recordingRevision ?? revision)
        return Document(summary: summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                        transcript: transcript, previousRevision: transcript != nil && transcript?.recordingRevision != revision)
    }

    enum Match: String {
        case title, summary, notes, transcript

        init(_ kind: LibraryPassage.Kind) {
            switch kind {
            case .title: self = .title
            case .summary: self = .summary
            case .notes: self = .notes
            case .transcript: self = .transcript
            }
        }
    }

    static func search(_ meetings: [Self], for term: String) async throws -> [URL: Match] {
        var matches = [URL: Match]()
        for meeting in meetings {
            try Task.checkCancellation()
            let date = meeting.started.formatted(date: .complete, time: .shortened)
            if "\(meeting.title) \(date) \(meeting.id.lastPathComponent)".localizedStandardContains(term) {
                matches[meeting.id] = .title
            } else {
                let doc = await document(meeting.id)
                if doc.summary.localizedStandardContains(term) {
                    matches[meeting.id] = .summary
                } else if doc.transcript?.segments.contains(where: { $0.matches(term) }) == true {
                    matches[meeting.id] = .transcript
                }
            }
        }
        return matches
    }
}

extension Transcript.Segment {
    var displayName: String {
        switch speaker {
        case "me": "You"
        case "them": "Them"
        default: speaker
        }
    }

    func matches(_ term: String) -> Bool {
        term.isEmpty || text.localizedStandardContains(term) || displayName.localizedStandardContains(term)
    }
}

@MainActor @Observable
final class MeetingLibrary {
    @Observable final class Live {
        let meeting: LocalMeeting
        var elapsed = "0:00"
        var stream: String?
        var quiet = false
        var segments = [Transcript.Segment]()

        init(meeting: LocalMeeting, stream: String?) {
            self.meeting = meeting
            self.stream = stream
        }
    }

    let root: URL
    let player = MeetingPlayer.forRecordings()
    @ObservationIgnored private weak var samplePlayer: MeetingPlayer?

    func beginSpeakerReview() -> MeetingPlayer {
        player.pause()
        samplePlayer?.held = true
        let sample = MeetingPlayer.forRecordings()
        samplePlayer = sample
        updatePlaybackHold()
        return sample
    }

    private func updatePlaybackHold() {
        let held = startingDir != nil || live != nil
        player.held = held
        samplePlayer?.held = held
    }
    var record: () -> Void = {}
    var review: (URL) -> Void = { _ in }
    var resume: () -> Void = {}
    var openFolder: () -> Void = {}
    var resumable: URL?
    var readOnly = false
    var startingDir: URL? {
        didSet { updatePlaybackHold() }
    }
    var starting: Bool { startingDir != nil }
    var failure: String?
    var live: Live? {
        didSet { updatePlaybackHold() }
    }
    var processing = Set<String>()
    var failed = Set<String>()
    var loading = true
    var unreadable = false
    private(set) var meetings: [LocalMeeting] = []
    private(set) var selection: URL?
    private(set) var document: LocalMeeting.Document?
    private(set) var matches: [URL: LocalMeeting.Match] = [:]
    /// The best matching passage of each meeting in the current search, when the index answered it.
    private(set) var hits: [URL: LibraryHit] = [:]
    /// The passage a search result was opened at, for the reader to bring into view.
    private(set) var landing: LibraryHit?
    private var ranked: [LocalMeeting]?
    /// The first line of each meeting's summary, by folder name, once the index has read it.
    private(set) var previews: [String: String] = [:]
    var searching = false
    var query = "" {
        didSet {
            if query != oldValue {
                openWhenReady = false
                search()
            }
        }
    }
    var find = ""
    var showTranscript: Bool?
    var focusSearch = false
    var focusFind = false
    var copied = false

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private let index: LibraryIndex?
    private var openWhenReady = false

    convenience init(root: URL) {
        self.init(root: root, index: LibraryIndex(at: LibraryIndex.location(for: root)))
    }

    /// Without an index, search reads each meeting's documents every time.
    init(root: URL, index: LibraryIndex?) {
        self.root = root
        self.index = index
    }

    var selected: LocalMeeting? {
        if let live, selection == live.meeting.id { return live.meeting }
        return meetings.first { $0.id == selection }
    }

    var isLive: Bool { live != nil && selection == live?.meeting.id }
    var transcriptVisible: Bool {
        isLive || (showTranscript ?? (document?.summary.isEmpty == true && document?.hasTranscript == true))
    }
    var segments: [Transcript.Segment] {
        if isLive { return live?.segments ?? [] }
        return document?.transcript?.segments ?? []
    }
    var copyText: String {
        guard transcriptVisible else { return document?.summary ?? "" }
        return segments.map { "[\(Transcript.clock($0.start_ms))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
    }
    var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The meetings to list: everything newest first or, while searching, the matches best first.
    var results: [LocalMeeting] {
        let all = term.isEmpty
        if !all, let ranked { return ranked.filter { $0.id != live?.meeting.id } }
        return meetings.filter { $0.id != live?.meeting.id && (all || matches[$0.id] != nil) }
    }

    func refresh() {
        scanTask?.cancel()
        scanTask = Task {
            do {
                let list = try await LocalMeeting.scan(root)
                guard !Task.isCancelled else { return }
                meetings = list.filter { $0.id != startingDir && $0.id != live?.meeting.id }
                unreadable = false
                reindex()
                if !isLive, !meetings.contains(where: { $0.id == selection }) {
                    select(live?.meeting.id ?? meetings.first?.id)
                } else {
                    read()
                }
                search()
            } catch {
                guard !Task.isCancelled else { return }
                unreadable = true
            }
            loading = false
        }
    }

    func select(_ dir: URL?, fromSearch: Bool = false) {
        openWhenReady = false
        copied = false
        focusFind = false
        let match = fromSearch ? dir.flatMap { matches[$0] } : nil
        landing = fromSearch ? dir.flatMap { hits[$0] } : nil
        showTranscript = match == .transcript ? true : nil
        find = match == .transcript ? landing.map { $0.words(for: term) } ?? term : ""
        if dir != selection {
            document = nil
            selection = dir
            read()
        }
    }

    /// Rename a meeting for display. The folder and its recording are left
    /// alone; an empty title returns to the automatic one.
    func rename(_ dir: URL, to title: String) {
        change(dir) { $0.title = title }
    }

    func setPinned(_ dir: URL, _ pinned: Bool) {
        change(dir) { $0.pinned = pinned }
    }

    private func change(_ dir: URL, _ edit: (inout MeetingUserData) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == dir }) else { return }
        do {
            let user = try MeetingUserData.update(in: dir, edit)
            meetings[index].pinned = user.pinned
            meetings[index].named = MeetingTitle.sidecar(in: dir)
            if let row = ranked?.firstIndex(where: { $0.id == dir }) { ranked?[row] = meetings[index] }
            reindex(only: [dir.lastPathComponent])
            if !term.isEmpty { search() }
        } catch {
            failure = "Couldn’t save that change. Check access to your recordings folder."
        }
    }

    func move(_ delta: Int) {
        let entries = results
        let index = entries.firstIndex { $0.id == selection }.map { $0 + delta } ?? 0
        guard entries.indices.contains(index) else { return }
        select(entries[index].id, fromSearch: true)
    }

    func openFirstResult() {
        if searching { openWhenReady = true }
        else if let first = results.first { select(first.id, fromSearch: true) }
    }

    func read() {
        readTask?.cancel()
        guard let selection, !isLive else { return }
        readTask = Task {
            let doc = await LocalMeeting.document(selection)
            guard !Task.isCancelled else { return }
            document = doc
        }
    }

    /// Bring the search index up to date in the background. Passes run one after another.
    private func reindex(only folders: Set<String>? = nil) {
        guard let index else { return }
        let list = meetings, earlier = indexTask
        indexTask = Task(priority: .utility) {
            await earlier?.value
            let changed = (try? await index.sync(list, only: folders)) ?? false
            if changed || previews.isEmpty, let lines = try? await index.previews(), lines != previews { previews = lines }
        }
    }

    func search() {
        searchTask?.cancel()
        let term = term
        searching = !term.isEmpty
        guard searching else {
            matches = [:]
            hits = [:]
            ranked = nil
            return
        }
        if index != nil, LibraryHit.needles(term).joined().count < 2 {
            // One letter says too little to search what was said; narrow the list by title.
            ranked = meetings.filter { $0.title.localizedStandardContains(term) }
            matches = Dictionary(uniqueKeysWithValues: (ranked ?? []).map { ($0.id, .title) })
            hits = [:]
            searching = false
            if openWhenReady { openFirstResult() }
            return
        }
        let indexing = indexTask
        searchTask = Task {
            if let index, await show(term, from: index, after: indexing) {
                guard !Task.isCancelled else { return }
            } else {
                guard !Task.isCancelled else { return }
                hits = [:]
                ranked = nil
                matches = [:]
                guard (try? await Task.sleep(for: .milliseconds(200))) != nil,
                      let result = try? await LocalMeeting.search(meetings, for: term),
                      !Task.isCancelled else { return }
                matches = result
            }
            searching = false
            if openWhenReady { openFirstResult() }
        }
    }

    /// Answer from the index: at once from what it already holds, then again
    /// when a pass that was under way has finished. False when the index
    /// cannot answer and the documents have to be read instead.
    private func show(_ term: String, from index: LibraryIndex, after indexing: Task<Void, Never>?) async -> Bool {
        do {
            if let indexing {
                if await index.populated {
                    let found = try await index.search(term)
                    guard !Task.isCancelled else { return true }
                    show(found)
                }
                await indexing.value
            }
            guard !Task.isCancelled else { return true }
            guard await index.populated else {
                if meetings.isEmpty { show([]) }
                return meetings.isEmpty
            }
            let found = try await index.search(term)
            guard !Task.isCancelled else { return true }
            show(found)
            return true
        } catch {
            return Task.isCancelled
        }
    }

    private func show(_ found: [LibraryHit]) {
        var listed = [String: LocalMeeting](minimumCapacity: meetings.count)
        for meeting in meetings { listed[meeting.id.lastPathComponent] = meeting }
        var order = [(meeting: LocalMeeting, score: Double)](), best = [URL: LibraryHit](), kinds = [URL: LocalMeeting.Match]()
        for hit in found {
            guard let meeting = listed[hit.folder] else { continue }
            order.append((meeting, hit.score))
            if !hit.snippet.isEmpty { best[meeting.id] = hit }
            kinds[meeting.id] = LocalMeeting.Match(hit.kind)
        }
        // Equally good matches, such as everything a very common word finds, read newest first.
        order.sort { $0.score == $1.score ? $0.meeting.started > $1.meeting.started : $0.score > $1.score }
        ranked = order.map(\.meeting)
        hits = best
        matches = kinds
    }

    func started(_ meeting: LocalMeeting, stream: String?) {
        startingDir = nil
        query = ""
        resumable = nil
        live = Live(meeting: meeting, stream: stream)
        document = nil
        readTask?.cancel()
        select(meeting.id)
    }

    func stopped(processing enabled: Bool) {
        guard let dir = live?.meeting.id else { return }
        if enabled { processing.insert(dir.lastPathComponent) }
        failed.remove(dir.lastPathComponent)
        resumable = dir
        if isLive {
            find = ""
            showTranscript = nil
        }
        live = nil
        refresh()
    }

    /// A document in this meeting's folder was written: its transcript, summary, notes or a sidecar.
    func outputChanged(_ folder: String) {
        if selection?.lastPathComponent == folder { read() }
        if let row = meetings.firstIndex(where: { $0.id.lastPathComponent == folder }) {
            let named = MeetingTitle.sidecar(in: meetings[row].id)
            if meetings[row].named != named { meetings[row].named = named }
        }
        reindex(only: [folder])
        if !term.isEmpty { search() }
    }
}
