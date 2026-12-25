import AVFoundation
import Foundation
import Synchronization

/// Post-recording pipeline: a serial queue of session folders to transcribe.
/// mic.caf → "me", system.caf → "them"; each track's segments are shifted by
/// its start offset, merged by timestamp, and written as transcript.json
/// (canonical) plus transcript.md (readable). Work this install started is
/// listed in `WorkLedger`; `resumePending()` finishes exactly that list at
/// launch, so a crash or quit mid-transcription retries on next run while
/// every other folder in the archive is left alone. Failures append to the
/// session's transcribe.log and never block later jobs.
actor TranscriptionCoordinator {
    /// Which engine the configuration asks for and how one is built.
    struct Engines: Sendable {
        var policy: @Sendable () -> TranscriptionPolicy = { .current }
        var make: @Sendable (TranscriptionPolicy) -> TranscriptionEngine? = TranscriptionCoordinator.engine
    }

    enum Status: Sendable {
        case idle
        case transcribing(session: String, queued: Int)
        case written(session: String)
        case finished(session: String, failed: Bool)
        case failed(session: String)
    }

    private var queue: [URL] = []
    private nonisolated let active = Mutex(false)
    nonisolated var isProcessing: Bool { active.withLock { $0 } || library.isSending }
    private var draining = false {
        didSet { active.withLock { $0 = draining || regenerating > 0 } }
    }
    private var regenerating = 0 {
        didSet { active.withLock { $0 = draining || regenerating > 0 } }
    }
    private var engine: TranscriptionEngine?
    private let library: LibrarySync
    private let notesDir: @Sendable () -> URL?
    private let summaryDestination: @Sendable () -> SummaryDestination
    private let hasSummaryKey: @Sendable (SummaryDestination) -> Bool
    private let generateSummary: @Sendable (SummaryRequest) async throws -> Summarizer.Output
    private let engines: Engines
    private var lastFailure: String?
    private var statusHandler: (@Sendable (Status) -> Void)?

    init(library: LibrarySync = LibrarySync(tracking: .ledger),
         notesDir: @escaping @Sendable () -> URL? = Config.notesDir,
         hasSummaryKey: @escaping @Sendable (SummaryDestination) -> Bool = { Config.apiKey($0.rawValue) != nil },
         summaryDestination: @escaping @Sendable () -> SummaryDestination = Config.summaryDestination,
         engines: Engines = Engines(),
         generateSummary: @escaping @Sendable (SummaryRequest) async throws -> Summarizer.Output = Summarizer.summarize(_:)) {
        self.library = library
        self.notesDir = notesDir
        self.summaryDestination = summaryDestination
        self.hasSummaryKey = hasSummaryKey
        self.engines = engines
        self.generateSummary = generateSummary
    }

    func setStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) {
        statusHandler = handler
    }

    /// The user renamed a meeting: pass the displayed title to the library
    /// if, and only if, that meeting is already uploaded there.
    func titleChanged(_ dir: URL, to title: String) async {
        guard !EngineAccess.browseOnly else { return }
        await library.rename(dir, to: title)
    }

    func saveMeetSpeakers(_ edits: MeetSpeakers, in dir: URL) async throws {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        try await library.saveMeetSpeakers(edits, in: dir)
    }

    /// Queue a finished session. With transcription disabled in config, the
    /// on_stop hook still fires — it just gets an untranscribed folder.
    func enqueue(_ sessionDir: URL, policy: TranscriptionPolicy) {
        guard !EngineAccess.browseOnly, CaptureMarker.state(in: sessionDir) == .clear else { return }
        guard policy != .recordOnly else {
            WorkLedger.finish(.transcript, for: sessionDir)
            publish(.finished(session: sessionDir.lastPathComponent, failed: false))
            runHook(for: sessionDir)
            return
        }
        start(sessionDir)
    }

    /// The single entry point for acting on an existing meeting because the
    /// user asked. Whether its audio may go to the configured engine is
    /// `MeetingPolicy`'s decision: a pinned meeting only to its own engine, an
    /// unpinned one only after the person confirmed (`MeetingPolicy.grant`).
    /// `.transcribe` (also the retry after a failure) is the only way a
    /// meeting this install did not record reaches a transcription engine.
    /// Throws the state that rules the action out.
    func request(_ action: MeetingWork.Action, for dir: URL) async throws {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        switch action {
        case .transcribe:
            let state = MeetingWork.state(of: dir, policy: engines.policy())
            guard state == .untranscribed(nil) else { throw MeetingWork.Refused(state: state) }
            start(dir)
        case .summarize(let id, let plan):
            let fresh = try SummaryRegeneration.plan(for: dir, current: summaryDestination(), hasKey: hasSummaryKey)
            guard fresh.matches(plan), fresh.consent == nil else {
                throw MeetingWork.SummaryRefused(message: fresh.consent?.message ?? "The meeting or its settings changed. Try again.")
            }
            let template = SummaryTemplates.template(id)
            guard id == nil || template != nil else {
                throw MeetingWork.SummaryRefused(message: "That summary template is no longer available.")
            }
            regenerating += 1
            defer { regenerating -= 1 }
            let result = await SummaryRegeneration.run(in: dir, template: template, plan: plan,
                current: summaryDestination(), hasKey: hasSummaryKey, generate: generateSummary)
            for line in result.log { log(dir, line) }
            guard result.written else {
                publish(.finished(session: dir.lastPathComponent, failed: true))
                throw MeetingWork.SummaryRefused(message: result.failure?.message ?? "The summary could not be updated. Try again.")
            }
            _ = mirrorNotes(from: dir, revision: plan.revision, prior: result.replaced)
            await library.summaryChanged(dir, revision: plan.revision)
            publish(.finished(session: dir.lastPathComponent, failed: false))
        }
    }

    private func start(_ dir: URL) {
        WorkLedger.begin(.transcript, for: dir, revision: (try? SessionMeta.read(from: dir))?.revision)
        guard !queue.contains(dir) else { return }
        queue.append(dir)
        drainIfIdle()
    }

    /// Finish what this install left outstanding in `root`: transcripts for
    /// its own recordings and explicit requests, their notes mirrors and their
    /// library uploads. The recordings folder itself is never enumerated, so
    /// meetings from an older version or another Mac are not read, written,
    /// transcribed, mirrored or uploaded here. Oldest first by folder name.
    func resumePending(root: URL) async {
        guard !EngineAccess.browseOnly else { return }
        let policy = engines.policy()
        let work = WorkLedger.entries(in: root).sorted { $0.folder < $1.folder }
        guard !work.isEmpty else { return }
        func dir(_ entry: WorkLedger.Entry) -> URL { root.appendingPathComponent(entry.folder, isDirectory: true) }
        await library.resumePending(work.filter { $0.steps.contains(.sync) }.map(dir))
        guard policy != .recordOnly else { return }

        var resumed = 0
        for entry in work where entry.steps.contains(.transcript) {
            let dir = dir(entry)
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                WorkLedger.finish(.transcript, for: dir)
                continue
            }
            guard CaptureMarker.state(in: dir) == .clear else { continue }
            guard let meta = try? SessionMeta.read(from: dir), meta.revision == entry.revision,
                  meta.policy != .recordOnly else {
                WorkLedger.finish(.transcript, for: dir)
                continue
            }
            if meta.isPublished(in: dir) {
                if mirrorNotes(from: dir, revision: meta.revision) { WorkLedger.finish(.transcript, for: dir) }
            } else if MeetingPolicy.decide(.audio, for: dir, provider: policy.rawValue).isAllowed, !queue.contains(dir) {
                // Pinned to the engine configured now, or an unpinned meeting
                // the person already confirmed for it. Never anything else.
                queue.append(dir)
                resumed += 1
            }
        }
        if resumed > 0 {
            FileHandle.standardError.write(Data("resuming \(resumed) untranscribed session(s)\n".utf8))
        }
        drainIfIdle()
    }

    /// Which of `entries` could be transcribed under `policy`. A property of
    /// each folder only; being eligible never queues anything by itself.
    static func pending(_ entries: [URL], policy: TranscriptionPolicy) -> [URL] {
        guard policy != .recordOnly else { return [] }
        return entries.filter {
            // `MeetingPolicy` rules on the pins; a meeting that only needs
            // the person's confirmation is still a candidate.
            if case .refused = MeetingPolicy.decide(.audio, for: $0, provider: policy.rawValue) { return false }
            guard let meta = try? SessionMeta.read(from: $0) else { return false }
            return !meta.isPublished(in: $0)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Copy a published meeting's summary into the notes folder. Runs after
    /// publication, and again at launch for a meeting whose transcript step is
    /// still listed: that is one whose copy failed last time (volume offline,
    /// crash mid-copy). False only when the copy should be tried again.
    private func mirrorNotes(from dir: URL, revision: UUID?, prior: String? = nil) -> Bool {
        guard let notesRoot = notesDir() else { return true }
        return syncNotes(from: dir, revision: revision, notesRoot: notesRoot, prior: prior)
    }

    // MARK: -

    private func drainIfIdle() {
        guard !draining, !queue.isEmpty else { return }
        draining = true
        lastFailure = nil
        Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            var failed = false
            defer { publish(.finished(session: dir.lastPathComponent, failed: failed)) }
            publish(.transcribing(session: dir.lastPathComponent, queued: queue.count))
            do {
                guard try await transcribe(dir, policy: engines.policy()) else { continue }
                runHook(for: dir)
            } catch {
                log(dir, "transcription failed: \(error)")
                lastFailure = dir.lastPathComponent
                failed = true
                notifyUser(
                    title: "quill — transcription failed",
                    body: "\(dir.lastPathComponent) — see transcribe.log"
                )
            }
        }
        await engine?.release()
        engine = nil
        publish(lastFailure.map { .failed(session: $0) } ?? .idle)
        draining = false
        // An enqueue that landed between the loop exiting and the release
        // finishing would otherwise sit until the next enqueue.
        drainIfIdle()
    }

    func transcribe(_ dir: URL, policy: TranscriptionPolicy = .current,
                    using prepared: TranscriptionEngine? = nil) async throws -> Bool {
        guard !EngineAccess.browseOnly, CaptureMarker.state(in: dir) == .clear else { return false }
        let meta = try SessionMeta.read(from: dir)
        // Decided again here, for the engine about to be used: a meeting can
        // wait in the queue while Settings change, and consent given for one
        // engine is not consent for another.
        guard policy != .recordOnly, MeetingPolicy.decide(.audio, for: dir, provider: policy.rawValue).isAllowed,
              !meta.isPublished(in: dir) else { return false }
        let engine: TranscriptionEngine
        if let prepared { engine = prepared } else { engine = try await preparedEngine(policy) }
        guard engine.name == policy.rawValue else { return false }
        let transcript = try await assemble(dir, meta: meta, engine: engine)
        guard try await library.beginPublication(transcript, in: dir, metadata: meta.snapshot) else { return false }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("transcript.partial.json"))
        log(dir, "done — \(transcript.segments.count) segments")
        publish(.written(session: dir.lastPathComponent))
        if meta.meet {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("transcript.previous.json"))
        }
        let prior = retireSummary(in: dir, revision: meta.revision)
        if !transcript.segments.isEmpty {
            await summarize(transcript: transcript, meta: meta, to: dir)
        }
        await library.finishPublication(dir)
        guard meta.isCurrent(in: dir) else { return false }
        if mirrorNotes(from: dir, revision: meta.revision, prior: prior) {
            WorkLedger.finish(.transcript, for: dir)
        }
        if prepared == nil {
            if transcript.unreadableTracks != nil {
                notifyUser(title: "quill — partial transcript",
                           body: "Some recovered audio was unreadable. Only the available tracks were transcribed.")
            } else {
                notifyUser(title: "quill — transcript ready", body: dir.lastPathComponent)
            }
        }
        return true
    }

    enum Incomplete: Error { case tracks, gap }

    func assemble(_ dir: URL, meta: SessionMeta, engine: TranscriptionEngine) async throws -> Transcript {
        // Locked segments/gaps captured by the streaming STT pass, keyed by
        // track file. Tracks without streaming data fall back to batch.
        let streamed = StreamingIndex.read(from: dir)

        let previous: Transcript?
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path) {
            previous = try Transcript.read(dir)
        } else {
            previous = meta.meet ? try? Transcript.read(dir, file: "transcript.previous.json") : nil
        }
        let completed = Set(previous?.completedFiles ?? (previous == nil ? [] : meta.legacyFiles))
        guard !meta.tracks.isEmpty, completed.isSubset(of: meta.tracks.map(\.file)) else { throw Incomplete.tracks }
        var merged = previous?.segments ?? []
        var fresh = [Transcript.Segment]()
        var unreadable = [String]()
        var labels = VoiceLabels(previous: previous?.voiceCount ?? 0)
        let previousLegs = completed.isEmpty ? (previous?.meetTrackCount ?? 0) / 2 : 0
        var failed = false
        var progress = try BatchProgress.load(dir, meta: meta, engine: engine.name)
        for track in meta.tracks where track.leg >= previousLegs && !completed.contains(track.file) {
            if meta.emptyTracks.contains(track.file) { continue }
            let remote = meta.meet && track.speaker == "them"
            let audio = dir.appendingPathComponent(track.file)
            guard FileManager.default.fileExists(atPath: audio.path) else {
                log(dir, "missing track \(track.file)")
                if meta.recovered { unreadable.append(track.file) } else { failed = true }
                continue
            }
            // One bad track (empty, truncated) shouldn't cost us the other's
            // transcript — log it and keep going.
            let segments: [TranscriptSegment]
            // A stream that ran to its end covers the whole track, words or
            // not: a silent side (the system track of an in-person meeting)
            // is finished, not something to upload again in one piece.
            if let entry = streamed?[track.file],
               (meta.revision == nil && !meta.recovered) || entry.finished,
               entry.finished || !entry.words.isEmpty || !entry.gaps.isEmpty {
                log(dir, "merging streamed \(track.file) "
                    + "(\(entry.words.count) words, \(entry.gaps.count) gaps)")
                var trackSegments = Segmentizer.segments(from: entry.words)
                if remote {
                    for segment in trackSegments { _ = labels.number(for: segment.voice) }
                }
                for gap in entry.gaps.sorted(by: { $0.from < $1.from }) {
                    if meta.recovered, (MeetingRecovery.audioSeconds(audio) ?? 0) <= 0 {
                        unreadable.append(track.file)
                        break
                    }
                    let key = "\(track.file):\(gap.from)-\(gap.to)"
                    do {
                        if let saved = progress.results[key] {
                            trackSegments += saved
                        } else {
                            let result = try await transcribeRange(
                                file: audio, from: gap.from, to: gap.to, engine: engine, diarize: remote)
                            progress.save(result, for: key, in: dir)
                            trackSegments += result
                        }
                    } catch {
                        log(dir, "gap fill \(track.file) \(gap.from)-\(gap.to)s: \(error)")
                        failed = true
                    }
                }
                segments = trackSegments.sorted { $0.start < $1.start }
            } else if let saved = progress.results[track.file] {
                segments = saved
            } else {
                log(dir, "transcribing \(track.file) (\(engine.name))")
                do {
                    segments = try await engine.transcribe(audio, diarize: remote)
                    progress.save(segments, for: track.file, in: dir)
                } catch {
                    log(dir, "failed \(track.file): \(error)")
                    if meta.recovered {
                        switch error {
                        case XAISttEngine.EngineError.unreadableAudio, ParakeetEngine.EngineError.unreadableAudio:
                            unreadable.append(track.file)
                            continue
                        default: break
                        }
                    }
                    failed = true
                    continue
                }
            }
            let offset = TimeInterval(track.offsetMs) / 1000
            fresh += segments.map {
                let voice = remote ? labels.number(for: $0.voice) : nil
                return Transcript.Segment(
                    speaker: remote ? Transcript.remote(voice) : track.speaker,
                    start_ms: Int(($0.start + offset) * 1000),
                    end_ms: Int(($0.end + offset) * 1000),
                    text: $0.text, voice: voice
                )
            }
        }
        guard !failed, unreadable.isEmpty || !fresh.isEmpty else { throw Incomplete.tracks }
        // Only what was transcribed just now is tidied; turns published by an
        // earlier leg stay exactly as they are.
        let cleaned = TranscriptCleanup.apply(fresh)
        if cleaned.echoes > 0 {
            log(dir, "marked \(cleaned.echoes) microphone segment(s) as probably repeating the other side (speaker bleed); nothing was removed")
        }
        merged += cleaned.segments
        merged.sort { $0.start_ms < $1.start_ms }

        return Transcript(
            engine: engine.name,
            model: engine.model,
            created_at: ISO8601DateFormatter().string(from: Date()),
            segments: merged, meetTrackCount: meta.meet ? meta.tracks.count : nil,
            recordingRevision: meta.revision, completedFiles: meta.tracks.map(\.file).filter { !unreadable.contains($0) },
            unreadableTracks: unreadable.isEmpty ? nil : unreadable
        )
    }

    /// Batch-transcribe one time range of a track file (a streaming reconnect
    /// gap). Decodes the span from the CAF to a temp PCM file, runs the
    /// regular engine over it, and offsets the results to track time.
    private func transcribeRange(
        file: URL, from start: Double, to end: Double, engine: TranscriptionEngine, diarize: Bool
    ) async throws -> [TranscriptSegment] {
        let source = try AVAudioFile(forReading: file)
        let rate = source.processingFormat.sampleRate
        guard start >= 0, end > start, end * rate < Double(Int64.max) else { throw Incomplete.gap }
        let first = Int64((start * rate).rounded())
        var remaining = Int64((end * rate).rounded()) - first
        guard remaining > 0, let buffer = AVAudioPCMBuffer(
            pcmFormat: source.processingFormat, frameCapacity: 8192) else { throw Incomplete.gap }
        source.framePosition = first

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-gap-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let out = try AVAudioFile(forWriting: tmp, settings: source.processingFormat.settings)
        while remaining > 0 {
            let count = AVAudioFrameCount(min(remaining, 8192))
            try source.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0, buffer.frameLength <= count else { throw Incomplete.gap }
            try out.write(from: buffer)
            remaining -= Int64(buffer.frameLength)
        }
        out.close()

        return try await engine.transcribe(tmp, diarize: diarize).map {
            TranscriptSegment(start: $0.start + start, end: $0.end + start, text: $0.text, voice: $0.voice)
        }
    }

    private func preparedEngine(_ policy: TranscriptionPolicy) async throws -> TranscriptionEngine {
        if let engine, engine.name == policy.rawValue { return engine }
        await engine?.release()
        self.engine = nil
        guard let engine = engines.make(policy) else { throw CancellationError() }
        try await engine.prepare()
        self.engine = engine
        return engine
    }

    static func engine(for policy: TranscriptionPolicy) -> TranscriptionEngine? {
        switch policy {
        case .xai:
            return XAISttEngine()
        case .parakeet:
            if !Config.transcriptionKeyTerms().isEmpty {
                FileHandle.standardError.write(Data(
                    "note: transcription.key_terms ignored — Parakeet cannot accept vocabulary hints\n".utf8
                ))
            }
            return ParakeetEngine()
        case .recordOnly:
            return nil
        }
    }

    /// Optional, best-effort: ask the configured LLM to summarize the just-
    /// written transcript. Failures are logged, never propagated — the
    /// transcript is the artifact; the summary is a convenience on top. Start
    /// and finish are logged so a slow/billed request time is visible in
    /// transcribe.log.
    private func summarize(transcript: Transcript, meta: SessionMeta, to dir: URL) async {
        guard let destination = meta.allowedSummary(current: summaryDestination()),
              meta.isCurrent(in: dir) else { return }
        let model = Config.summaryModelResolved(for: destination)
        log(dir, "summarizing with \(destination.rawValue)/\(model)")
        let result = await SummaryRun.run(
            transcript, in: dir, meta: meta.snapshot, revision: meta.revision, destination: destination, model: model,
            generate: generateSummary, isCurrent: { meta.isCurrent(in: dir) })
        for line in result.log { log(dir, line) }
    }

    private func retireSummary(in dir: URL, revision: UUID?) -> String? {
        guard revision != nil else { return nil }
        let prior = SummaryDocument.retire(in: dir)
        for failure in prior.failures { log(dir, failure) }
        return prior.summary
    }

    private func syncNotes(from dir: URL, revision: UUID?, notesRoot: URL, prior: String? = nil) -> Bool {
        guard let summary = Transcript.currentSummary(in: dir, revision: revision) else { return true }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: notesRoot, withIntermediateDirectories: true)
        } catch {
            log(dir, "notes dir create failed: \(error)")
            return false
        }
        let session = dir.lastPathComponent
        let dst = notesRoot.appendingPathComponent("quill-summary-\(session).md")
        do {
            if fm.fileExists(atPath: dst.path) {
                let contents = try Data(contentsOf: dst)
                if contents == Data(summary.utf8) { return true }
                guard let prior, contents == Data(prior.utf8) else {
                    log(dir, "existing notes differ from the prior generated summary; leaving them unchanged")
                    return true
                }
                try Data(summary.utf8).write(to: dst, options: .atomic)
            } else {
                try Data(summary.utf8).write(to: dst, options: .withoutOverwriting)
            }
            return true
        } catch {
            log(dir, "notes summary.md copy failed: \(error)")
            return false
        }
    }

    /// Fires the configured on_stop shell command with the session directory
    /// as its sole argument, after the transcript exists (or immediately after
    /// recording when transcription is disabled).
    private func runHook(for dir: URL) {
        guard CaptureMarker.state(in: dir) == .clear, let cmd = Config.onStop() else { return }
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", "\(cmd) \"$0\"", dir.path]
        do {
            try task.run()
        } catch {
            log(dir, "on_stop hook failed to launch: \(error)")
        }
    }

    private func log(_ dir: URL, _ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        let url = dir.appendingPathComponent("transcribe.log")
        if let handle = FileHandle(forWritingAtPath: url.path) {
            defer { try? handle.close() }
            guard (try? handle.seekToEnd()) != nil else { return }
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    private func publish(_ status: Status) {
        statusHandler?(status)
    }
}

private struct BatchProgress: Codable {
    let revision: UUID?
    let engine: String
    var results = [String: [TranscriptSegment]]()

    static func load(_ dir: URL, meta: SessionMeta, engine: String) throws -> Self {
        if let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.partial.json")),
           let progress = try? JSONDecoder().decode(Self.self, from: data),
           progress.revision == meta.revision, progress.engine == engine { return progress }
        let progress = Self(revision: meta.revision, engine: engine)
        if meta.policy == nil {
            try JSONEncoder().encode(progress).write(to: dir.appendingPathComponent("transcript.partial.json"), options: .atomic)
        }
        return progress
    }

    mutating func save(_ result: [TranscriptSegment], for key: String, in dir: URL) {
        results[key] = result
        try? JSONEncoder().encode(self).write(to: dir.appendingPathComponent("transcript.partial.json"), options: .atomic)
    }
}

/// Index of transcript.streaming.jsonl: per track file, the locked words
/// (track-relative seconds) and the reconnect gaps that were never streamed.
struct StreamingIndex {
    struct Entry {
        var words: [TimedWord] = []
        var gaps: [(from: Double, to: Double)] = []
        var finished = false
    }

    static func read(from dir: URL) -> [String: Entry]? {
        let url = dir.appendingPathComponent("transcript.streaming.jsonl")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        var index: [String: Entry] = [:]
        let decoder = JSONDecoder()
        let lines = data.split(separator: 0x0a)
        for (number, line) in lines.enumerated() {
            guard let record = try? decoder.decode(StreamRecord.self, from: line) else {
                // A last line with no newline after it is a record the app
                // never finished writing: ignore it, keep the rest.
                if number == lines.count - 1, data.last != 0x0a { break }
                return nil
            }
            var entry = index[record.track] ?? Entry()
            if record.finished == true {
                entry.finished = true
            } else if let gap = record.gap, gap.count == 2 {
                entry.gaps.append((gap[0], gap[1]))
            } else if let base = record.base, let words = record.words {
                entry.words.append(contentsOf: words.map { $0.shifted(by: base) })
            } else {
                return nil
            }
            index[record.track] = entry
        }
        return index.isEmpty ? nil : index
    }
}

/// The slice of meta.json the coordinator needs: which files exist, who they
/// represent, and how far each track started after the earliest one.
struct SessionMeta {
    struct Track {
        let file: String
        let speaker: String
        let offsetMs: Int
        let leg: Int
    }

    let tracks: [Track]
    let snapshot: Data
    let recovered: Bool
    let meet: Bool
    let policy: TranscriptionPolicy?
    let summary: SummaryDestination
    let revision: UUID?
    let emptyTracks: Set<String>
    let legacyFiles: [String]

    func isPublished(in dir: URL) -> Bool {
        let file = dir.appendingPathComponent("transcript.json")
        guard let revision else { return FileManager.default.fileExists(atPath: file.path) }
        struct Header: Decodable { let recordingRevision: UUID }
        guard let data = try? Data(contentsOf: file),
              let header = try? JSONDecoder().decode(Header.self, from: data) else { return false }
        return header.recordingRevision == revision
    }

    func allowedSummary(current: SummaryDestination) -> SummaryDestination? {
        policy != .recordOnly && summary != .disabled && current == summary ? summary : nil
    }

    func isCurrent(in dir: URL) -> Bool {
        CaptureMarker.state(in: dir) == .clear && (try? Data(contentsOf: dir.appendingPathComponent("meta.json"))) == snapshot
    }

    enum MetaError: Error, CustomStringConvertible {
        case unreadable(URL)

        var description: String {
            switch self {
            case .unreadable(let url): return "can't parse \(url.path)"
            }
        }
    }

    static func read(from dir: URL) throws -> SessionMeta {
        let url = dir.appendingPathComponent("meta.json")
        guard
            let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let files = json["files"] as? [String: Any]
        else { throw MetaError.unreadable(url) }

        // Values are either a single file/offset (one recording leg) or an
        // array (resumed sessions append one entry per leg). Sessions from
        // before offsets were captured default to 0 — tracks start within
        // tens of milliseconds of each other anyway.
        let offsets = json["start_offset_ms"] as? [String: Any] ?? [:]
        func list<T>(_ value: Any?) -> [T] {
            if let array = value as? [T] { return array }
            if let single = value as? T { return [single] }
            return []
        }
        var tracks: [Track] = []
        for (speaker, key) in [("me", "mic"), ("them", "system")] {
            let fileList: [String] = list(files[key])
            let offsetList: [Int] = list(offsets[key])
            for (i, file) in fileList.enumerated() {
                tracks.append(Track(
                    file: file,
                    speaker: speaker,
                    offsetMs: i < offsetList.count ? offsetList[i] : 0, leg: i
                ))
            }
        }
        var policy = (json["transcription_policy"] as? String).flatMap(TranscriptionPolicy.init(rawValue:))
        guard json["transcription_policy"] == nil || policy != nil else { throw MetaError.unreadable(url) }
        let partial = dir.appendingPathComponent("transcript.partial.json")
        if policy == nil, FileManager.default.fileExists(atPath: partial.path) {
            let progress = try JSONDecoder().decode(BatchProgress.self, from: Data(contentsOf: partial))
            policy = TranscriptionPolicy(rawValue: progress.engine)
        }
        let summary = (json["summary_destination"] as? String).flatMap(SummaryDestination.init(rawValue:))
        let revision = (json["recordingRevision"] as? String).flatMap(UUID.init(uuidString:))
        guard json["recordingRevision"] == nil || revision != nil else { throw MetaError.unreadable(url) }
        return SessionMeta(tracks: tracks, snapshot: data, recovered: json["recovered"] as? Bool == true,
                           meet: json["google_meet"] as? Bool == true,
                           policy: policy, summary: summary ?? .disabled, revision: revision,
                           emptyTracks: Set(json["empty_tracks"] as? [String] ?? []),
                           legacyFiles: json["legacy_files"] as? [String] ?? [])
    }
}
