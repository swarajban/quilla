import Foundation
import Observation

struct LocalMeeting: Identifiable, Equatable, Sendable {
    let id: URL
    let started: Date
    var duration: Int
    let meet: Bool
    var capture: CaptureMarker.State = .clear
    /// The displayed title and where it came from, once the folder has been read. Listing fills it in so
    /// that showing, sorting and matching thousands of titles never re-derives one.
    var named: MeetingTitle.Resolved?
    var pinned = false
    /// Action items the user ticked off, by `ActionItem.key`.
    var done: Set<String> = []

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
            let user = MeetingUserData.read(in: dir)
            meeting.named = MeetingTitle.resolve(in: dir, started: meeting.started, user: user)
            meeting.pinned = user.pinned
            meeting.done = user.done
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
        var meeting: LocalMeeting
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
    var recordNow: () -> Void = {}
    var generateSummary: (@MainActor (URL, String?, SummaryRegeneration.Plan) async throws -> Void)?
    var generatingSummaries = Set<URL>()
    var review: (URL) -> Void = { _ in }
    /// Ask the engine to transcribe one meeting: the explicit per-meeting action behind Transcribe and Try Again.
    var transcribe: ((URL) async throws -> Void)?
    var waitingForTranscription = Set<String>()
    var resume: () -> Void = {}
    var openFolder: () -> Void = {}
    var resumable: URL?
    /// Recording is unavailable or this is a browse-only launch: nothing is written into a meeting folder,
    /// not even a rename or a pin.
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
    /// What the sidebar lists, in order: date groups with pinned meetings first or, while searching, the results.
    private(set) var sections: [LibrarySection] = []
    /// The row whose title is being edited in place.
    var renaming: URL? {
        didSet { if renaming == readerRename { readerRename = nil } }
    }
    private(set) var readerRename: URL?

    func beginReaderRename(_ dir: URL) {
        readerRename = dir
        renaming = nil
    }

    func endReaderRename(_ dir: URL) {
        if readerRename == dir { readerRename = nil }
    }
    /// The meeting waiting for the user to confirm moving it to the Trash.
    var trashing: LocalMeeting?
    /// What people agreed to do, across every listed meeting, newest meeting first, once the index has
    /// read the summaries. `done` reflects the user's ticks.
    private(set) var actionItems: [ActionItem] = []
    /// The right-hand side shows the action items instead of one meeting.
    var showingActions = false
    @ObservationIgnored private var recorded: [String: [ActionItem]] = [:]
    /// Folders that hold audio but never got their details, so they are not listed: a recording that was
    /// cut off before its first clean stop, or one left by an older version. Found after each listing.
    private(set) var unlisted: [MeetingRecovery.Candidate] = []
    var showingUnlisted = false
    /// The unlisted folder being added to the library right now, and what went wrong with the last one.
    private(set) var recovering: URL?
    var recoveryFailure: String?
    var recoveryNotice: String?
    @ObservationIgnored var findUnlisted: @Sendable (URL) -> [MeetingRecovery.Candidate] = { root in
        // Interrupted first recordings are already listed, with their own notice.
        MeetingRecovery.candidates(in: root).filter { candidate in
            !candidate.interrupted && candidate.audio.allSatisfy { file in
                guard let modified = try? candidate.dir.appendingPathComponent(file)
                    .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
                return modified.timeIntervalSinceNow < -180
            }
        }
    }
    @ObservationIgnored var rebuild: @Sendable (URL) throws -> [String] = {
        try MeetingRecovery.rebuild($0, liveTranscript: false).unreadableTracks
    }
    @ObservationIgnored private var unlistedTask: Task<Void, Never>?
    @ObservationIgnored private var openWhenListed: (dir: URL, unreadable: [String])?
    /// The folder to reopen at the first listing, and where each later choice is remembered. Set by the window.
    @ObservationIgnored var restoring: String?
    @ObservationIgnored var remember: (String?) -> Void = { _ in }
    /// Whether the engine still has work queued or in flight for this folder (transcription waiting its
    /// turn, an upload under way). Set by the app controller; such a meeting cannot be moved to the Trash.
    @ObservationIgnored var busy: (String) -> Bool = { _ in false }
    /// Called after a meeting left the library because the user moved it to the Trash or its folder was
    /// removed in Finder, so whoever remembers that folder (the meeting offered for Resume) can forget it.
    @ObservationIgnored var removed: (URL) -> Void = { _ in }
    /// Where this meeting's summary is mirrored in the notes folder, when one is configured.
    @ObservationIgnored var notesMirror: (String) -> URL? = { folder in
        Config.notesDir()?.appendingPathComponent("quill-summary-\(folder).md")
    }
    /// Called after the user renames a meeting or clears its rename, with its folder and the title now shown,
    /// for whoever mirrors titles elsewhere. Never called for automatic title changes.
    @ObservationIgnored var titleChanged: (URL, String) -> Void = { _, _ in }
    @ObservationIgnored var recycle: (URL) throws -> Void = { dir in
        #if canImport(Darwin)
        try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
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
    var showNotes = false
    var focusSearch = false
    var focusFind = false
    var copied = false

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var repaired = false
    /// Passes of the search index still under way; search results may be incomplete until it is zero.
    private(set) var indexing = 0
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
        guard let selection, let row = positions[selection.lastPathComponent], meetings.indices.contains(row),
              meetings[row].id == selection else { return nil }
        return meetings[row]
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
    /// The meetings as listed: pinned first then newest first or, while searching, the matches best first.
    var results: [LocalMeeting] { sections.flatMap(\.meetings) }

    /// Where each folder sits in `meetings`, so a search result or the selection is found without a walk.
    @ObservationIgnored private var positions: [String: Int] = [:]

    private func reposition() {
        positions = Dictionary(meetings.enumerated().map { ($1.id.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Rebuild the sections after the meetings, the search or the day changed.
    func regroup() {
        let live = live?.meeting.id
        guard !term.isEmpty else {
            sections = LibrarySection.group(meetings.filter { $0.id != live })
            return
        }
        let found = (ranked ?? meetings.filter { matches[$0.id] != nil }).filter { $0.id != live }
        sections = found.isEmpty ? [] : [LibrarySection(
            id: "results", title: found.count == 1 ? "1 result" : "\(found.count) results", meetings: found)]
    }

    /// List the recordings folder again. With `quietly`, as when the app comes back to the front, nothing
    /// is re-read or redrawn unless a meeting appeared, disappeared or changed in the listing.
    func refresh(quietly: Bool = false) {
        scanTask?.cancel()
        scanTask = Task {
            do {
                let list = try await LocalMeeting.scan(root).filter { $0.id != startingDir && $0.id != live?.meeting.id }
                guard !Task.isCancelled else { return }
                if quietly, !unreadable, !loading, list == meetings { return }
                meetings = list
                unreadable = false
                reposition()
                regroup()
                tally()
                reindex()
                lookForUnlisted()
                let restored = restoring.flatMap { positions[$0] }.map { meetings[$0].id }
                restoring = nil
                if let (added, unreadable) = openWhenListed, let row = positions[added.lastPathComponent] {
                    openWhenListed = nil
                    select(added)
                    let seconds = meetings[row].duration
                    if !unreadable.isEmpty {
                        let tracks = unreadable.joined(separator: ", ")
                        let estimate = seconds > 0 ? " The estimated duration (\(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)))) may include missing audio." : ""
                        recoveryNotice = "Added to the library, but Quilla couldn’t read \(tracks).\(estimate) Check the audio in Finder. Saved live words are still in the folder."
                    } else if seconds == 0 {
                        recoveryNotice = "Added to the library, but the audio may be damaged. Check the files in Finder."
                    } else if MeetingSidecar.missing("transcript.json", in: added) {
                        let duration = Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))
                        recoveryNotice = "Added to the library. The full recording (\(duration)) still needs transcription. No audio was sent."
                    }
                } else if !isLive, !meetings.contains(where: { $0.id == selection }) {
                    select(live?.meeting.id ?? restored ?? meetings.first?.id)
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
        recoveryNotice = nil
        if dir != nil { showingActions = false }
        openWhenReady = false
        copied = false
        focusFind = false
        showNotes = false
        let match = fromSearch ? dir.flatMap { matches[$0] } : nil
        landing = fromSearch ? dir.flatMap { hits[$0] } : nil
        showTranscript = match == .transcript ? true : nil
        find = match == .transcript ? landing.map { $0.words(for: term) } ?? term : ""
        if dir != selection {
            document = nil
            selection = dir
            if renaming != dir { renaming = nil }
            if !loading { remember(dir?.lastPathComponent) }
            read()
        }
    }

    /// Rename a meeting for display. The folder and its recording are left
    /// alone; an empty title returns to the automatic one.
    func rename(_ dir: URL, to title: String) {
        let meeting = live?.meeting.id == dir ? live?.meeting : positions[dir.lastPathComponent].flatMap {
            meetings.indices.contains($0) ? meetings[$0] : nil
        }
        guard let meeting, meeting.id == dir else { return }
        let before = MeetingTitle.forSync(in: dir, started: meeting.started).text
        change(dir) { $0.title = title }
        let after = MeetingTitle.forSync(in: dir, started: meeting.started).text
        if after != before { titleChanged(dir, after) }
    }

    func setPinned(_ dir: URL, _ pinned: Bool) {
        change(dir) { $0.pinned = pinned }
    }

    private func change(_ dir: URL, _ edit: (inout MeetingUserData) -> Void) {
        let recording = live?.meeting.id == dir
        guard recording || positions[dir.lastPathComponent] != nil else { return }
        guard !readOnly else {
            failure = "Quilla is read-only right now, so that change wasn’t saved."
            return
        }
        do {
            let user = try MeetingUserData.update(in: dir, edit)
            if recording, var meeting = live?.meeting {
                // The meeting being recorded is not in the list, but it can be renamed all the same.
                meeting.pinned = user.pinned
                meeting.done = user.done
                meeting.named = MeetingTitle.resolve(in: dir, started: meeting.started, user: user)
                live?.meeting = meeting
                return
            }
            guard let index = positions[dir.lastPathComponent], meetings.indices.contains(index) else { return }
            let before = meetings[index].title
            if meetings[index].done != user.done {
                meetings[index].done = user.done
                tally()
            }
            meetings[index].pinned = user.pinned
            meetings[index].named = MeetingTitle.resolve(in: dir, started: meetings[index].started, user: user)
            if let row = ranked?.firstIndex(where: { $0.id == dir }) { ranked?[row] = meetings[index] }
            regroup()
            // A pin changes nothing that can be searched; only a new title is worth another look.
            guard meetings[index].title != before else { return }
            reindex(only: [dir.lastPathComponent])
            if !term.isEmpty { search() }
        } catch is MeetingUserData.Damaged {
            failure = "This meeting’s user.json can’t be read, so it was left as it is and the change wasn’t saved."
        } catch {
            failure = "Couldn’t save that change. Check access to your recordings folder."
        }
    }

    /// The listed meeting in this folder of the recordings folder, if there is one.
    func meeting(inFolder folder: String) -> LocalMeeting? {
        positions[folder].flatMap { meetings.indices.contains($0) ? meetings[$0] : nil }
    }

    /// Tick an action item off, or put it back. Remembered in that meeting's user.json; the summary is not edited.
    func setDone(_ item: ActionItem, _ done: Bool) {
        guard let original = recorded[item.folder]?.first(where: { $0.key == item.key }) else { return }
        let key = original.done ? "open:" + item.key : item.key
        change(root.appendingPathComponent(item.folder, isDirectory: true)) {
            if original.done == done { $0.done.remove(key) } else { $0.done.insert(key) }
        }
    }

    /// Put the recorded action items of the listed meetings in list order, with the user's ticks.
    private func tally() {
        guard !recorded.isEmpty else {
            if !actionItems.isEmpty { actionItems = [] }
            return
        }
        var all = [ActionItem]()
        for meeting in meetings {
            guard let items = recorded[meeting.id.lastPathComponent] else { continue }
            all += items.map { item in
                var item = item
                item.done = meeting.done.contains(item.key) || (item.done && !meeting.done.contains("open:" + item.key))
                return item
            }
        }
        if all != actionItems { actionItems = all }
        if all.isEmpty { showingActions = false }
    }

    /// Why this meeting cannot go to the Trash right now, or nil when it can.
    func trashBlocker(_ meeting: LocalMeeting) -> String? {
        if readOnly { return "Quilla is read-only right now." }
        if meeting.id == live?.meeting.id || meeting.id == startingDir { return "Stop the recording first." }
        if !meeting.interrupted, processing.contains(meeting.id.lastPathComponent) {
            return "Wait until this meeting has finished processing."
        }
        if busy(meeting.id.lastPathComponent) { return "Wait until this meeting has finished processing and syncing." }
        return nil
    }

    /// What moving this meeting to the Trash takes with it and, plainly, what it leaves behind.
    func trashNote(_ meeting: LocalMeeting) -> String {
        let folder = meeting.id.lastPathComponent
        var stays = [String]()
        if !MeetingSidecar.missing("library-sync.json", in: meeting.id) {
            stays.append("the copy already synced to your web library, which connected agents can still read")
        }
        if let mirror = notesMirror(folder), !MeetingSidecar.missing(mirror.lastPathComponent, in: mirror.deletingLastPathComponent()) {
            stays.append("the summary copy in your notes folder (\(mirror.lastPathComponent))")
        }
        return "Its recording, transcript, summary and notes move to the Trash together. You can put them back from the Trash in Finder."
            + (stays.isEmpty ? "" : " Not removed: \(stays.joined(separator: ", and ")).")
    }

    /// Move a meeting's whole folder to the Trash. Only ever called for one
    /// meeting the user picked and confirmed.
    func trash(_ dir: URL) {
        guard let index = meetings.firstIndex(where: { $0.id == dir }), trashBlocker(meetings[index]) == nil else { return }
        do {
            try recycle(dir)
        } catch {
            failure = "Couldn’t move “\(meetings[index].title)” to the Trash. Check access to your recordings folder."
            return
        }
        forget(dir)
    }

    /// Meetings whose summary, notes or transcript mention `term`, best first, without changing the sidebar's search.
    func mentions(of term: String, limit: Int) async -> [(meeting: LocalMeeting, hit: LibraryHit)] {
        if indexing > 0 { await indexTask?.value }
        guard let index, let found = try? await index.search(term, limit: limit) else { return [] }
        return found.prefix(limit).compactMap { hit in
            guard !hit.snippet.isEmpty, let row = positions[hit.folder], meetings.indices.contains(row),
                  meetings[row].id != live?.meeting.id else { return nil }
            return (meetings[row], hit)
        }
    }

    /// Open a meeting at a passage found outside the sidebar's own results.
    func open(_ dir: URL?, at hit: LibraryHit?) {
        guard let dir else { return }
        if let hit {
            hits[dir] = hit
            matches[dir] = LocalMeeting.Match(hit.kind)
        }
        select(dir, fromSearch: true)
    }

    private func lookForUnlisted() {
        unlistedTask?.cancel()
        let root = root, find = findUnlisted
        unlistedTask = Task {
            let found = await Task.detached(priority: .utility) { find(root) }.value
            guard !Task.isCancelled else { return }
            let listed = Set(meetings.map(\.id)).union([startingDir, live?.meeting.id].compactMap { $0 })
            let fresh = found.filter { !listed.contains($0.dir) }
            if fresh != unlisted { unlisted = fresh }
            if fresh.isEmpty { showingUnlisted = false }
        }
    }

    /// Add one unlisted recording to the library, because the user asked for that folder: its missing
    /// details are written beside the audio, which is not changed, and nothing is sent anywhere.
    func recover(_ candidate: MeetingRecovery.Candidate) {
        guard recovering == nil, unlisted.contains(candidate), candidate.dir != startingDir,
              candidate.dir != live?.meeting.id else { return }
        guard !readOnly else {
            recoveryFailure = "Quilla is read-only right now, so nothing was added."
            return
        }
        recover(candidate.dir, interrupted: nil)
    }

    func recoverInterrupted(_ meeting: LocalMeeting) {
        guard !readOnly, recovering == nil, selected?.id == meeting.id, selected?.capture == meeting.capture,
              meeting.id != startingDir, meeting.id != live?.meeting.id,
              case .interrupted(let marker) = meeting.capture, marker.leg == 0 else { return }
        recover(meeting.id, interrupted: marker)
    }

    private func recover(_ dir: URL, interrupted: CaptureMarker?) {
        let rebuild = rebuild
        recovering = dir
        recoveryFailure = nil
        Task {
            do {
                let unreadable = try await Task.detached {
                    if let interrupted {
                        guard CaptureMarker.state(in: dir) == .interrupted(interrupted),
                              let candidate = MeetingRecovery.candidate(dir) else { throw MeetingRecovery.Failure.notRecoverable }
                        for name in candidate.audio {
                            let changed = try dir.appendingPathComponent(name)
                                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                            guard let changed, changed.timeIntervalSinceNow < -180 else {
                                throw RecentAudio()
                            }
                        }
                    }
                    return try rebuild(dir)
                }.value
                unlisted.removeAll { $0.dir == dir }
                showingUnlisted = false
                openWhenListed = (dir, unreadable)
                refresh()
            } catch {
                recoveryFailure = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn’t add that recording. Check access to your recordings folder."
                if interrupted != nil, selection == dir { recoveryNotice = recoveryFailure }
            }
            recovering = nil
        }
    }

    private struct RecentAudio: LocalizedError {
        var errorDescription: String? {
            "The audio changed recently. Make sure recording has stopped on every Mac, then wait three minutes and try again."
        }
    }

    /// Take a meeting whose folder is no longer there (removed or renamed in Finder) out of the list and
    /// open its neighbour. False when it was not listed.
    @discardableResult
    private func forget(_ dir: URL) -> Bool {
        guard let index = positions[dir.lastPathComponent], meetings.indices.contains(index), meetings[index].id == dir
        else { return false }
        let listed = results
        let position = listed.firstIndex { $0.id == dir }
        meetings.remove(at: index)
        reposition()
        tally()
        ranked?.removeAll { $0.id == dir }
        hits[dir] = nil
        matches[dir] = nil
        processing.remove(dir.lastPathComponent)
        failed.remove(dir.lastPathComponent)
        if resumable == dir { resumable = nil }
        if renaming == dir { renaming = nil }
        regroup()
        if selection == dir {
            let next = position.flatMap { spot in listed.indices.contains(spot + 1) ? listed[spot + 1] : listed[..<spot].last }
            select(next?.id)
        }
        reindex()
        removed(dir)
        return true
    }

    /// Select the first listed meeting whose title starts with what was typed.
    func typeSelect(_ prefix: String) {
        guard !prefix.isEmpty, let match = results.first(where: {
            $0.title.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }) else { return }
        select(match.id)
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
        guard MeetingSidecar.isFolder(selection) || !forget(selection) else { return }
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
        indexing += 1
        indexTask = Task(priority: .utility) {
            await earlier?.value
            var changed = false
            do {
                changed = try await index.sync(list, only: folders)
            } catch is CancellationError {
            } catch {
                // A cache that went bad after it was opened is emptied and read again, once per launch,
                // rather than leaving search on the slow path for good.
                if !repaired {
                    repaired = true
                    if (try? await index.reset()) != nil { changed = (try? await index.sync(list)) ?? false }
                }
            }
            if changed || previews.isEmpty, let lines = try? await index.previews(), lines != previews { previews = lines }
            if changed || recorded.isEmpty, let items = try? await index.actions(), items != recorded {
                recorded = items
                tally()
            }
            indexing -= 1
        }
    }

    func rankedFolders(for words: String, limit: Int) async -> [String]? {
        guard let index else { return nil }
        if indexing > 0 { await indexTask?.value }
        guard !Task.isCancelled, await index.populated,
              let hits = try? await index.passages(words, any: true, limit: limit) else { return nil }
        var seen = Set<String>()
        return hits.map(\.folder).filter { seen.insert($0).inserted }
    }

    /// Throw the search index away and read every meeting again. Only on request; the index is a cache.
    func rebuildIndex() {
        guard let index else { return }
        let earlier = indexTask
        indexing += 1
        indexTask = Task(priority: .utility) {
            await earlier?.value
            try? await index.reset()
            indexing -= 1
        }
        reindex()
        if !term.isEmpty { search() }
    }

    func search() {
        searchTask?.cancel()
        let term = term
        searching = !term.isEmpty
        guard searching else {
            matches = [:]
            hits = [:]
            ranked = nil
            regroup()
            return
        }
        if index != nil, LibraryHit.needles(term).joined().count < 2 {
            // One letter says too little to search what was said; narrow the list by title.
            ranked = meetings.filter { $0.title.localizedStandardContains(term) }
            matches = Dictionary(uniqueKeysWithValues: (ranked ?? []).map { ($0.id, .title) })
            hits = [:]
            searching = false
            regroup()
            if openWhenReady { openFirstResult() }
            return
        }
        // Only a pass still under way is worth waiting for; otherwise one query answers.
        let pass = indexing > 0 ? indexTask : nil
        searchTask = Task {
            if let index, await show(term, from: index, after: pass) {
                guard !Task.isCancelled else { return }
            } else {
                guard !Task.isCancelled else { return }
                hits = [:]
                ranked = nil
                matches = [:]
                regroup()
                guard (try? await Task.sleep(for: .milliseconds(200))) != nil,
                      let result = try? await LocalMeeting.search(meetings, for: term),
                      !Task.isCancelled else { return }
                matches = result
                regroup()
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
        var order = [(meeting: LocalMeeting, score: Double)](), best = [URL: LibraryHit](), kinds = [URL: LocalMeeting.Match]()
        for hit in found {
            guard let row = positions[hit.folder], meetings.indices.contains(row) else { continue }
            let meeting = meetings[row]
            order.append((meeting, hit.score))
            if !hit.snippet.isEmpty { best[meeting.id] = hit }
            kinds[meeting.id] = LocalMeeting.Match(hit.kind)
        }
        // Equally good matches, such as everything a very common word finds, read newest first.
        order.sort { $0.score == $1.score ? $0.meeting.started > $1.meeting.started : $0.score > $1.score }
        ranked = order.map(\.meeting)
        defer { regroup() }
        hits = best
        matches = kinds
    }

    func started(_ meeting: LocalMeeting, stream: String?) {
        startingDir = nil
        query = ""
        resumable = nil
        var meeting = meeting
        if meeting.named == nil {
            // A resumed or calendar-named recording keeps its title while it records.
            let user = MeetingUserData.read(in: meeting.id)
            meeting.named = MeetingTitle.resolve(in: meeting.id, started: meeting.started, user: user)
            meeting.pinned = user.pinned
        }
        live = Live(meeting: meeting, stream: stream)
        regroup()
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
        if var finished = live?.meeting {
            // Listed at once, with the title it had while recording, so the reader does not blink to a
            // spinner while the folder is read again.
            if let row = positions[dir.lastPathComponent], meetings.indices.contains(row) {
                meetings[row].named = finished.named
                meetings[row].pinned = finished.pinned
            } else {
                finished.duration = max(finished.duration, Int(Date().timeIntervalSince(finished.started)))
                meetings.insert(finished, at: meetings.firstIndex { $0.started < finished.started } ?? meetings.count)
                reposition()
            }
        }
        live = nil
        regroup()
        refresh()
    }

    /// A document in this meeting's folder was written: its transcript, summary, notes or a sidecar.
    func outputChanged(_ folder: String) {
        if selection?.lastPathComponent == folder { read() }
        if let row = positions[folder], meetings.indices.contains(row) {
            let named = MeetingTitle.resolve(in: meetings[row].id, started: meetings[row].started)
            if meetings[row].named != named {
                meetings[row].named = named
                regroup()
            }
        }
        reindex(only: [folder])
        if !term.isEmpty { search() }
    }
}
