import Foundation
import Synchronization

final class TrackWrites: Sendable {
    private let closed = Mutex(false)
    private let failure = Atomic(false)

    var failed: Bool { failure.load(ordering: .relaxed) }
    func fail() { failure.store(true, ordering: .relaxed) }

    func write(_ operation: () throws -> Void) throws {
        try closed.withLock { closed in
            guard !closed else { throw CocoaError(.fileWriteUnknown) }
            do {
                try operation()
            } catch {
                fail()
                throw error
            }
        }
    }

    func close() {
        closed.withLock { $0 = true }
    }
}

enum TranscriptionPolicy: String, Sendable {
    case recordOnly, xai, parakeet

    static var current: Self {
        guard Config.transcriptionEnabled() else { return .recordOnly }
        return Config.transcriptionEngine() == "xai" ? .xai : .parakeet
    }

    func permits(_ recorded: Self?) -> Bool {
        self != .recordOnly && (recorded == nil || recorded == self)
    }
}

/// One meeting recording: a timestamped folder holding two independent tracks
/// (mic = you, system = them) plus a meta.json written on clean stop. Tracks
/// are separate on purpose — whisper does better on clean single-source audio,
/// and two tracks give free two-party diarization.
final class RecordingSession: @unchecked Sendable {
    let dir: URL
    let startedAt = Date()
    let meet: Bool
    let policy: TranscriptionPolicy
    let summary: SummaryDestination
    enum ResumeError: Error { case incompatiblePolicy }

    let mic = MicRecorder()
    let system = SystemAudioRecorder()
    var writeFailed: Bool { mic.writes.failed || system.writes.failed }

    /// Live WebSocket STT while recording (xAI engine only) — feeds locked
    /// segments to transcript.streaming.jsonl so stop-time transcription is
    /// a merge, not a full batch. Nil when streaming is off or Parakeet.
    private(set) var streaming: StreamingSession?

    // Resume support: a resumed session writes new track files into the
    // existing folder and appends to meta.json rather than replacing it.
    private let resumeOriginStart: Date?
    /// Zero on the meeting's clock: transcript and note times count from here.
    var timelineStart: Date { resumeOriginStart ?? startedAt }
    private let library: LibraryMeeting?
    private var marker: CaptureMarker
    /// What the ledger held for this folder before a resume replaced it.
    private let priorWork: WorkLedger.Entry?
    /// Marks this folder as being recorded for as long as capture lasts.
    private let capture: ActiveCaptures.Hold
    private var micFile: String { marker.mic }
    private var systemFile: String { marker.system }
    private var stoppedTracks = [TrackStorage.ClosedTrack]()
    private var startedCapture = false

    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        // 24-hour clock, zero-padded (`HH`): keeps the timestamp part
        // strictly lexicographic = chronological, so folder sorting and the
        // name-based order of resume/recent lists stay correct.
        f.dateFormat = "yyyy-MM-dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Create the session folder under `root` (e.g. `2026-08-06-1430` or
    /// `2026-08-06-1430-team-sync` when named, suffixed on collision) without
    /// starting capture yet.
    init(root: URL, name: String? = nil, meet: Bool = false, policy: TranscriptionPolicy = .current,
         summary: SummaryDestination = Config.summaryDestination(),
         sync: @autoclosure () -> LibraryConfig = Config.library()) throws {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        self.meet = meet
        self.policy = policy
        self.summary = policy == .recordOnly ? .disabled : summary
        let base = Self.folderBase(for: name, at: startedAt)
        var candidate = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        dir = candidate
        resumeOriginStart = nil
        library = policy == .recordOnly ? nil : sync().destination.map {
            LibraryMeeting(id: UUID(), destination: $0, title: Self.name(from: base) ?? "Meeting")
        }
        marker = CaptureMarker(revision: UUID(), started: startedAt, leg: 0, meet: meet)
        try marker.begin(in: dir)
        priorWork = nil
        capture = ActiveCaptures.begin(dir)
        authorizeWork()
    }

    /// Resume a stopped meeting in place: new audio lands in the SAME folder
    /// as `mic.r1.caf`/`system.r1.caf` (suffix bumps per resume), meta.json
    /// gains track entries on stop. Keep the previous publication until the
    /// additional tracks have been processed successfully.
    init(resumeInto existing: URL, policy: TranscriptionPolicy = .current,
         summary: SummaryDestination = Config.summaryDestination(),
         sync: @autoclosure () -> LibraryConfig = Config.library()) throws {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        dir = existing
        self.policy = policy
        self.summary = policy == .recordOnly ? .disabled : summary
        let data = try Data(contentsOf: existing.appendingPathComponent("meta.json"))
        guard let meta = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let started = meta["started"] as? String, let origin = ISO8601DateFormatter().date(from: started),
              meta["transcription_policy"] as? String == policy.rawValue,
              meta["summary_destination"] as? String == self.summary.rawValue
        else { throw ResumeError.incompatiblePolicy }
        meet = meta["google_meet"] as? Bool == true
        resumeOriginStart = origin
        library = policy == .recordOnly ? nil : LibraryMeeting.resuming(in: existing, config: sync())

        let referenced = Set(try SessionMeta.read(from: existing).tracks.map(\.file))
        var n = 1
        while ["mic", "system"].contains(where: {
            let file = "\($0).r\(n).caf"
            return referenced.contains(file) || FileManager.default.fileExists(atPath: existing.appendingPathComponent(file).path)
        }) { n += 1 }
        marker = CaptureMarker(revision: UUID(), started: startedAt, leg: n, meet: meet)
        try marker.begin(in: dir)
        priorWork = WorkLedger.entry(for: dir)
        capture = ActiveCaptures.begin(dir)
        authorizeWork()
    }

    /// List this recording as work the engine may finish after a relaunch.
    /// Written before capture starts so a quit between stop and transcription
    /// loses nothing; record-only meetings are never listed.
    private func authorizeWork() {
        guard policy != .recordOnly else { return }
        WorkLedger.begin(.transcript, for: dir, revision: marker.revision)
    }

    // MARK: - Folder naming

    /// `<yyyy-MM-dd-HHmm>` plus an optional slugified name: the
    /// timestamp-first order keeps folders chronologically sortable by name;
    /// the name makes recurring meetings findable on disk and in the vault.
    static func folderBase(for name: String?, at date: Date) -> String {
        let ts = folderFormat.string(from: date)
        guard let name, !name.isEmpty else { return ts }
        let slug = slugify(name)
        return slug.isEmpty ? ts : "\(ts)-\(slug)"
    }

    /// Filesystem-safe token for arbitrary input: precomposed, lowercased,
    /// runs of non-alphanumerics collapse to a single dash, capped so a long
    /// pasted subject can't overflow the folder or vault file name. Unicode
    /// letters survive so non-English meeting names still read naturally.
    static func slugify(_ name: String) -> String {
        let precomposed = name.precomposedStringWithCanonicalMapping.lowercased()
        var out = ""
        var pendingDash = false
        for ch in precomposed {
            if ch.isLetter || ch.isNumber {
                if pendingDash { out.append("-"); pendingDash = false }
                out.append(ch)
            } else {
                pendingDash = !out.isEmpty && !out.hasSuffix("-")
            }
        }
        if out.count > 80 { out = String(out.prefix(80)) }
        // File names are limited in bytes, not characters: 80 letters of a
        // script that takes three bytes each would not fit beside the
        // timestamp, and the recording could not start.
        while out.utf8.count > 180 { out.removeLast() }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    private static let nameSlugRegex = try! NSRegularExpression(
        // The optional `[ap]` keeps names parseable in folders created by
        // the previous 12-hour naming scheme (`2026-08-06-0230p-team-sync`).
        pattern: "^\\d{4}-\\d{2}-\\d{2}-\\d{3,4}[ap]?-(.+)$"
    )

    /// The display name embedded in a named session folder
    /// (`2026-08-06-1430-team-sync` → `team sync`), or nil if the folder has
    /// no name. Used to surface recently used names at the next recording.
    static func name(from folder: String) -> String? {
        let range = NSRange(folder.startIndex..<folder.endIndex, in: folder)
        guard let match = Self.nameSlugRegex.firstMatch(in: folder, range: range),
              let slugRange = Range(match.range(at: 1), in: folder)
        else { return nil }
        let slug = String(folder[slugRange])
        // A pure-numeric slug is a collision suffix, not a name
        // (`2026-08-06-1430-2`).
        if slug.allSatisfy(\.isNumber) { return nil }
        let display = slug.replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return display.isEmpty ? nil : display
    }

    /// Start both tracks. If the mic fails after the system tap started, the
    /// tap is torn down so we never run half a session silently.
    func start() throws {
        // Sinks attach before start so the recorders set up their converter
        // chains; the streaming client itself connects lazily on first audio
        // (the track's sample rate doesn't exist before engine start).
        if policy == .xai, Config.transcriptionStreaming() {
            let previous = meet && resumeOriginStart != nil ? try? Transcript.read(dir) : nil
            let stream = StreamingSession(dir: dir, meet: meet, previousVoices: previous?.voiceCount ?? 0) { [weak self] in
                self?.writeFailed == false
            }
            mic.pcm16Sink = stream.attach(track: micFile) { [weak mic] in
                mic?.streamSampleRate ?? 0
            }
            system.pcm16Sink = stream.attach(track: systemFile) { [weak system] in
                system?.streamSampleRate ?? 0
            }
            streaming = stream
        }
        do {
            if let free = TrackStorage.available(at: dir), free <= TrackStorage.reserve {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try marker.pin(.init(audio: policy.rawValue, text: summary.rawValue), in: dir)
            try system.start(writingTo: dir.appendingPathComponent(systemFile))
            try mic.start(writingTo: dir.appendingPathComponent(micFile), meeting: true)
            startedCapture = true
        } catch {
            system.stop()
            streaming?.cancel()
            capture.end()
            if ![systemFile, micFile].contains(where: { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }) {
                marker.clear(in: dir)
                if let priorWork, priorWork.steps.contains(.transcript) {
                    WorkLedger.begin(.transcript, for: dir, revision: priorWork.revision)
                } else {
                    WorkLedger.finish(.transcript, for: dir)
                }
            }
            throw error
        }
    }

    /// Drain and close the streaming connections. Must complete before the
    /// session folder is enqueued for transcription.
    func finishStreaming() async {
        await streaming?.finish()
        let tracks = stoppedTracks
        stoppedTracks = []
        await Task.detached(priority: .utility) {
            for track in tracks { _ = try? track.compress() }
        }.value
    }

    /// Stop both tracks and write meta.json.
    @discardableResult
    func stop(destination: @autoclosure () -> URL? = Config.library().destination) -> Bool {
        mic.stop()
        system.stop()
        mic.writes.close()
        system.writes.close()
        // Capture is over either way; from here the folder is a finished or
        // an interrupted meeting like any other.
        defer { capture.end() }
        guard !writeFailed, CaptureMarker.state(in: dir) == .interrupted(marker) else { return false }

        let ended = Date()
        let iso = ISO8601DateFormatter()

        // The tracks don't start on the same buffer; record how far each
        // lags the earliest so transcript timestamps share one clock.
        let micStart = mic.firstBufferAt ?? startedAt
        let systemStart = system.firstBufferAt ?? startedAt
        let earliest = min(micStart, systemStart)

        var meta: [String: Any]
        if let origin = resumeOriginStart {
            guard let prior = try? SessionMeta.read(from: dir),
                  let existing = try? JSONSerialization.jsonObject(with: prior.snapshot) as? [String: Any],
                  var files = existing["files"] as? [String: Any] else { return false }
            // Merge into the existing meta: files/offsets become arrays with
            // one entry per recording leg. Resumed offsets anchor to the
            // original session start (within tens of ms of the original
            // tracks' clock — irrelevant at transcript granularity).
            func appended(_ key: String, _ dict: [String: Any], _ new: Any) -> [Any] {
                switch dict[key] {
                case let array as [Any]: return array + [new]
                case let single?: return [single, new]
                case nil: return [new]
                }
            }
            var offsets = existing["start_offset_ms"] as? [String: Any] ?? [:]
            files["mic"] = appended("mic", files, micFile)
            files["system"] = appended("system", files, systemFile)
            offsets["mic"] = appended(
                "mic", offsets, Int(micStart.timeIntervalSince(origin) * 1000))
            offsets["system"] = appended(
                "system", offsets, Int(systemStart.timeIntervalSince(origin) * 1000))
            meta = [
                "started": iso.string(from: origin),
                "ended": iso.string(from: ended),
                "duration_seconds": Int(ended.timeIntervalSince(origin)),
                "files": files,
                "start_offset_ms": offsets,
            ]
            meta["empty_tracks"] = existing["empty_tracks"]
            if prior.revision == nil, prior.isPublished(in: dir) {
                meta["legacy_files"] = prior.tracks.map(\.file)
            } else {
                meta["legacy_files"] = existing["legacy_files"]
            }
        } else {
            meta = [
                "started": iso.string(from: startedAt),
                "ended": iso.string(from: ended),
                "duration_seconds": Int(ended.timeIntervalSince(startedAt)),
                "files": ["mic": micFile, "system": systemFile],
                "start_offset_ms": [
                    "mic": Int(micStart.timeIntervalSince(earliest) * 1000),
                    "system": Int(systemStart.timeIntervalSince(earliest) * 1000),
                ],
            ]
        }
        meta["transcription_policy"] = policy.rawValue
        meta["summary_destination"] = summary.rawValue
        meta["recordingRevision"] = marker.revision.uuidString
        if policy != .recordOnly, mic.firstBufferAt != nil, system.firstBufferAt == nil {
            meta["empty_tracks"] = (meta["empty_tracks"] as? [String] ?? []) + [systemFile]
        }
        if meet { meta["google_meet"] = true }
        if let library, library.destination == destination() {
            meta["library"] = library.metadata
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
            marker.clear(in: dir)
            if startedCapture {
                stoppedTracks = [micFile, systemFile].compactMap { TrackStorage.ClosedTrack(dir.appendingPathComponent($0)) }
            }
            return true
        } catch {
            return false
        }
    }
}
