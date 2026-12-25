import AVFoundation
import Foundation

/// Explicit, local repair for a recording folder that has audio but no
/// meta.json: a capture that crashed before its first clean stop, or one left
/// behind by an older version. Such folders are invisible to the library.
///
/// `rebuild` writes the missing meta.json and, when the live transcript
/// sidecar survived, a transcript made only from the words already on disk.
/// Nothing is sent anywhere and no audio is decoded beyond its length. The
/// audio, the sidecar and every other file already there stay byte for byte
/// as they were; the only existing file touched is transcribe.log, which
/// gains one line. It runs for one folder, only when the user asks.
enum MeetingRecovery {
    struct Candidate: Equatable, Sendable {
        let dir: URL
        let started: Date
        /// Track files present, mic first.
        let audio: [String]
        /// Words saved by live transcription while it was recording.
        let liveWords: Int
        /// A capture marker is present: the library already lists this folder
        /// as Interrupted.
        let interrupted: Bool
    }

    struct Outcome: Equatable, Sendable {
        let segments: Int
        /// Seconds of audio the live transcript never covered.
        let untranscribedSeconds: Int
        let wroteTranscript: Bool
        var unreadableTracks: [String] = []
    }

    enum Failure: Error, Equatable, LocalizedError {
        case notRecoverable
        case alreadyListed
        case recording
        case recent
        case alreadyCopied

        var errorDescription: String? {
            switch self {
            case .recording: "This meeting is still being recorded."
            case .recent: "The audio changed recently. Make sure recording has stopped on every Mac, then wait three minutes and try again."
            case .alreadyCopied: "This continuation already has a recovered copy in the library."
            case .notRecoverable: "There is no recorded audio in this folder to recover."
            case .alreadyListed: "This meeting already has its details. Nothing was changed."
            }
        }
    }

    static func requireStable(_ audio: [String], in dir: URL) throws {
        for name in audio {
            let changed = try dir.appendingPathComponent(name)
                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            guard let changed, changed.timeIntervalSinceNow < -180 else { throw Failure.recent }
        }
    }

    static func copyContinuation(in dir: URL, marker: CaptureMarker,
                                 length: (URL) -> Double? = audioSeconds) throws -> (URL, [String]) {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        guard !ActiveCaptures.contains(dir) else { throw Failure.recording }
        guard marker.leg > 0, CaptureMarker.state(in: dir) == .interrupted(marker),
              let info = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink != true,
              let prior = try? SessionMeta.read(from: dir),
              let json = try? JSONSerialization.jsonObject(with: prior.snapshot) as? [String: Any],
              let audio = json["transcription_policy"] as? String, TranscriptionPolicy(rawValue: audio) != nil,
              let text = json["summary_destination"] as? String, SummaryDestination(rawValue: text) != nil
        else { throw Failure.notRecoverable }
        let pins = CaptureMarker.Pins(audio: audio, text: text)
        guard marker.pins == nil || marker.pins == pins else { throw Failure.notRecoverable }
        let copy = CaptureMarker(revision: marker.revision, started: marker.started, leg: 0, meet: marker.meet, pins: pins)
        let pairs = [(marker.mic, copy.mic), (marker.system, copy.system)].filter { size($0.0, in: dir) > 0 }
        guard !pairs.isEmpty, !prior.tracks.contains(where: { $0.file == marker.mic || $0.file == marker.system })
        else { throw Failure.notRecoverable }
        try requireStable(pairs.map(\.0), in: dir)
        let root = dir.deletingLastPathComponent()
        let name = RecordingSession.folderBase(for: "Recovered continuation", at: marker.started)
        let destination = root.appendingPathComponent("\(name)-\(marker.revision.uuidString)", isDirectory: true)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw Failure.alreadyCopied }
        let staging = root.appendingPathComponent(".recover-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        try copy.begin(in: staging)
        for (source, target) in pairs {
            try fm.copyItem(at: dir.appendingPathComponent(source), to: staging.appendingPathComponent(target))
            guard size(target, in: staging) > 0, size(target, in: staging) == size(source, in: dir)
            else { throw Failure.notRecoverable }
        }
        let outcome = try rebuild(staging, liveTranscript: false, length: length)
        try requireStable(pairs.map(\.0), in: dir)
        guard CaptureMarker.state(in: dir) == .interrupted(marker), !ActiveCaptures.contains(dir),
              try Data(contentsOf: dir.appendingPathComponent("meta.json")) == prior.snapshot else { throw Failure.recording }
        try fm.moveItem(at: staging, to: destination)
        return (destination, outcome.unreadableTracks)
    }

    static let tracks = [(file: "mic.caf", key: "mic", speaker: "me"), (file: "system.caf", key: "system", speaker: "them")]

    /// Folders directly inside `root` that `rebuild` would accept, newest
    /// first. Reads folder listings and the live transcript sidecar only.
    static func candidates(in root: URL) -> [Candidate] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        return dirs.compactMap { candidate(root.appendingPathComponent($0.lastPathComponent, isDirectory: true)) }
            .sorted { $0.started == $1.started ? $0.dir.path > $1.dir.path : $0.started > $1.started }
    }

    static func candidate(_ dir: URL) -> Candidate? {
        // A capture in progress looks exactly like an interrupted first leg.
        guard !ActiveCaptures.contains(dir) else { return nil }
        guard let info = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink != true,
              !exists("meta.json", in: dir) else { return nil }
        var marker: CaptureMarker?
        switch CaptureMarker.state(in: dir) {
        case .clear: break
        case .interrupted(let found) where found.leg == 0: marker = found
        default: return nil
        }
        let audio = tracks.map(\.file).filter { size($0, in: dir) > 0 }
        guard !audio.isEmpty else { return nil }
        let words = liveWords(in: dir).filter { audio.contains($0.key) }.values.reduce(0) { $0 + $1.words.count }
        return Candidate(dir: dir, started: marker?.started ?? started(of: dir, audio: audio), audio: audio,
                         liveWords: words, interrupted: marker != nil)
    }

    /// Give `dir` the metadata it is missing so the library lists it, and a
    /// transcript from the saved live words when there are any and
    /// `liveTranscript` is true. Pass false to leave it untranscribed, for a
    /// later explicit transcription with the configured engine.
    @discardableResult
    static func rebuild(_ dir: URL, liveTranscript: Bool = true,
                        length: (URL) -> Double? = audioSeconds) throws -> Outcome {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        guard !ActiveCaptures.contains(dir) else { throw Failure.recording }
        guard !exists("meta.json", in: dir) else { throw Failure.alreadyListed }
        guard let candidate = candidate(dir) else { throw Failure.notRecoverable }
        var marker: CaptureMarker?
        if case .interrupted(let found) = CaptureMarker.state(in: dir) { marker = found }
        if let pins = marker?.pins {
            guard TranscriptionPolicy(rawValue: pins.audio) != nil, SummaryDestination(rawValue: pins.text) != nil
            else { throw Failure.notRecoverable }
        }
        let live = liveWords(in: dir).filter { candidate.audio.contains($0.key) }
        let spoken = live.values.flatMap { $0.words.map(\.end) + $0.gaps.map(\.to) }.max() ?? 0
        var lengths = [String: Double]()
        for track in candidate.audio {
            if let seconds = length(dir.appendingPathComponent(track)), seconds.isFinite, seconds > 0 {
                lengths[track] = seconds
            }
        }
        let duration = max(lengths.values.max() ?? 0, spoken)
        let meet = marker?.meet ?? live["system.caf"]?.words.contains { $0.voice != nil } ?? false

        var outcome = Outcome(segments: 0, untranscribedSeconds: 0, wroteTranscript: false)
        if liveTranscript, candidate.liveWords > 0, !exists("transcript.json", in: dir), !exists("transcript.md", in: dir) {
            var segments = [Transcript.Segment]()
            var labels = VoiceLabels()
            var missing = 0.0
            for track in tracks where candidate.audio.contains(track.file) {
                let remote = meet && track.speaker == "them"
                let entry = live[track.file]
                for segment in Segmentizer.segments(from: (entry?.words ?? []).sorted { $0.start < $1.start }) {
                    let voice = remote ? labels.number(for: segment.voice) : nil
                    segments.append(.init(speaker: remote ? Transcript.remote(voice) : track.speaker,
                                          start_ms: Int(segment.start * 1000), end_ms: Int(segment.end * 1000),
                                          text: segment.text, voice: voice))
                }
                missing += entry?.gaps.reduce(0) { $0 + max(0, $1.to - $1.from) } ?? 0
                if entry == nil { missing += lengths[track.file] ?? 0 }
            }
            segments.sort { $0.start_ms < $1.start_ms }
            try Transcript(engine: "xai", model: "live transcript, recovered on this Mac",
                           created_at: ISO8601DateFormatter().string(from: Date()), segments: segments,
                           meetTrackCount: meet ? candidate.audio.count : nil, recordingRevision: marker?.revision,
                           completedFiles: marker == nil ? nil : candidate.audio).write(to: dir)
            outcome = Outcome(segments: segments.count, untranscribedSeconds: Int(missing.rounded()), wroteTranscript: true)
        }

        outcome.unreadableTracks = candidate.audio.filter { lengths[$0] == nil }
        let iso = ISO8601DateFormatter()
        var meta: [String: Any] = [
            "started": iso.string(from: candidate.started),
            "ended": iso.string(from: candidate.started.addingTimeInterval(duration)),
            "duration_seconds": Int(duration),
            "files": Dictionary(uniqueKeysWithValues: tracks.filter { candidate.audio.contains($0.file) }.map { ($0.key, $0.file) }),
            "start_offset_ms": Dictionary(uniqueKeysWithValues: tracks.filter { candidate.audio.contains($0.file) }.map { ($0.key, 0) }),
            "recovered": true,
        ]
        if meet { meta["google_meet"] = true }
        if let marker { meta["recordingRevision"] = marker.revision.uuidString }
        if let pins = marker?.pins {
            meta["transcription_policy"] = pins.audio
            meta["summary_destination"] = pins.text
        }
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        guard WorkLedger.finish(.transcript, for: dir) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: dir.appendingPathComponent("meta.json"), options: .withoutOverwriting)
        log(dir, outcome.wroteTranscript
            ? "recovered on this Mac from the live transcript: \(outcome.segments) segments, about \(outcome.untranscribedSeconds)s of audio not transcribed"
            : "recovered meeting details on this Mac; audio not transcribed")
        return outcome
    }

    static func audioSeconds(_ url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// The live transcript sidecar, tolerating a torn final line: the app
    /// stopped mid-append, which is exactly when recovery is needed.
    static func liveWords(in dir: URL) -> [String: StreamingIndex.Entry] {
        let url = dir.appendingPathComponent("transcript.streaming.jsonl")
        #if os(macOS)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else { return [:] }
        #endif
        guard size(url.lastPathComponent, in: dir) > 0, let data = try? Data(contentsOf: url) else { return [:] }
        var index = [String: StreamingIndex.Entry]()
        let decoder = JSONDecoder()
        for line in data.split(separator: 0x0a) {
            guard let record = try? decoder.decode(StreamRecord.self, from: line) else { continue }
            var entry = index[record.track] ?? StreamingIndex.Entry()
            if record.finished == true {
                entry.finished = true
            } else if let gap = record.gap, gap.count == 2, gap[0].isFinite, gap[1].isFinite {
                entry.gaps.append((gap[0], gap[1]))
            } else if let base = record.base, let words = record.words, base.isFinite {
                entry.words.append(contentsOf: words.map { $0.shifted(by: base) }.filter { $0.start.isFinite && $0.end.isFinite })
            }
            index[record.track] = entry
        }
        return index
    }

    private static let folderTime = try! NSRegularExpression(pattern: "^(\\d{4})-(\\d{2})-(\\d{2})-(\\d{1,2})(\\d{2})([ap])?(?:-|$)")

    /// When the recording began: the time in the folder name (both the
    /// 24-hour and the older 12-hour scheme), else the audio's creation date.
    static func started(of dir: URL, audio: [String], calendar: Calendar = .current) -> Date {
        let name = dir.lastPathComponent
        if let match = folderTime.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) {
            func part(_ i: Int) -> String? { Range(match.range(at: i), in: name).map { String(name[$0]) } }
            var hour = part(4).flatMap(Int.init) ?? 0
            if part(6) == "p", hour < 12 { hour += 12 }
            if part(6) == "a", hour == 12 { hour = 0 }
            let parts = DateComponents(year: part(1).flatMap(Int.init), month: part(2).flatMap(Int.init),
                                       day: part(3).flatMap(Int.init), hour: hour, minute: part(5).flatMap(Int.init))
            if hour < 24, (parts.minute ?? 60) < 60, let date = calendar.date(from: parts),
               calendar.component(.month, from: date) == parts.month, calendar.component(.day, from: date) == parts.day {
                return date
            }
        }
        let dates = audio.compactMap {
            let values = try? dir.appendingPathComponent($0).resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            return values?.creationDate ?? values?.contentModificationDate
        }
        return dates.min() ?? Date(timeIntervalSince1970: 0)
    }

    private static func exists(_ file: String, in dir: URL) -> Bool {
        (try? dir.appendingPathComponent(file).resourceValues(forKeys: [.isRegularFileKey])) != nil
    }

    private static func size(_ file: String, in dir: URL) -> Int {
        let info = try? dir.appendingPathComponent(file).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info?.isRegularFile == true, info?.isSymbolicLink != true else { return 0 }
        return info?.fileSize ?? 0
    }

    private static func log(_ dir: URL, _ message: String) {
        let line = Data("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8)
        let url = dir.appendingPathComponent("transcribe.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: url, options: .withoutOverwriting)
        }
    }
}
