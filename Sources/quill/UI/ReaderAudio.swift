import Foundation
import Observation

/// Where each recorded track sits on the meeting clock, the one transcript
/// timestamps use. A resumed meeting adds one pair of clips per leg, offset
/// from the original start, so there can be silence between legs.
struct AudioTimeline: Equatable, Sendable {
    struct Clip: Equatable, Sendable {
        let file: String
        let speaker: String
        let start: Double
        let duration: Double
        var end: Double { start + duration }
    }

    struct Cue: Equatable, Sendable {
        let clip: Int
        /// Seconds into the file.
        let at: Double
        /// Meeting seconds to wait before this clip starts.
        let delay: Double
    }

    private static let slack = 0.25
    private(set) var clips: [Clip] = []
    /// Tracks the meeting names that can't be played: gone, empty or unreadable.
    private(set) var missing: [String] = []
    var duration: Double { clips.map(\.end).max() ?? 0 }

    init() {}

    init(tracks: [(file: String, speaker: String, offsetMs: Int)], length: (String) -> Double?) {
        for track in tracks {
            // A clip must be long enough to hear and start within a week of the meeting's start.
            if let seconds = length(track.file), seconds.isFinite, seconds > 0.05, seconds < 604_800, track.offsetMs < 604_800_000 {
                clips.append(Clip(file: track.file, speaker: track.speaker,
                                  start: Double(max(0, track.offsetMs)) / 1000, duration: seconds))
            } else {
                missing.append(track.file)
            }
        }
        clips.sort { $0.start == $1.start ? $0.file < $1.file : $0.start < $1.start }
    }

    /// Where playback asked to start at `time` really starts: there when a
    /// clip covers it, else at the next clip. Nil once the audio is over.
    func resume(at time: Double) -> Double? {
        if clips.contains(where: { $0.start <= time && time < $0.end - 0.02 }) { return time }
        return clips.map(\.start).filter { $0 > time }.min()
    }

    /// The clips to start together for uninterrupted playback from `time`:
    /// everything up to the next silence between legs.
    func cues(from time: Double) -> [Cue] {
        var reach = time
        var cues = [Cue]()
        for (index, clip) in clips.enumerated() where clip.end - 0.02 > time {
            guard clip.start <= reach + Self.slack else { break }
            reach = max(reach, clip.end)
            cues.append(Cue(clip: index, at: max(0, time - clip.start), delay: max(0, clip.start - time)))
        }
        return cues
    }

    /// For each turn, the latest moment any turn up to it is still being spoken.
    static func reach(of segments: [Transcript.Segment]) -> [Int] {
        var latest = Int.min
        return segments.map { segment in
            latest = max(latest, segment.end_ms)
            return latest
        }
    }

    static func turn(at ms: Int, in segments: [Transcript.Segment]) -> Int? {
        turn(at: ms, in: segments, reach: reach(of: segments))
    }

    /// The turn being spoken at `ms`: the latest one still in progress, else
    /// the last one that started. Segments are in start order and `reach` is
    /// `reach(of: segments)`, which lets a long turn under many short ones be found.
    static func turn(at ms: Int, in segments: [Transcript.Segment], reach: [Int]) -> Int? {
        var low = 0, high = segments.count
        while low < high {
            let middle = (low + high) / 2
            if segments[middle].start_ms <= ms { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let last = low - 1
        var index = last
        while index >= 0, index < reach.count, reach[index] > ms {
            if segments[index].end_ms > ms { return index }
            index -= 1
        }
        return last
    }
}

/// What the transcript's find bar and speaker colours are worked out from.
enum TranscriptFind {
    /// The turns holding `query` in their words or speaker name, in order.
    static func matches(_ query: String, in segments: [Transcript.Segment]) -> [Int] {
        query.isEmpty ? [] : segments.indices.filter { segments[$0].matches(query) }
    }

    /// Each speaker other than you, numbered in the order they first speak.
    static func voices(in segments: [Transcript.Segment]) -> [String: Int] {
        var voices = [String: Int]()
        for segment in segments where segment.speaker != "me" && voices[segment.speaker] == nil {
            voices[segment.speaker] = voices.count
        }
        return voices
    }
}

/// One open audio file. AVAudioPlayer is the real one.
protocol AudioVoice: AnyObject {
    var currentTime: TimeInterval { get set }
    var rate: Float { get set }
    var isPlaying: Bool { get }
    var deviceCurrentTime: TimeInterval { get }
    func play(atTime time: TimeInterval) -> Bool
    func pause()
}

/// Plays one meeting's tracks together on the meeting clock. It only ever
/// reads the recording.
@MainActor @Observable
final class MeetingPlayer {
    static let speeds: [Float] = [1, 1.25, 1.5, 1.75, 2]
    private static let speedKey = "reader.playbackSpeed"

    private(set) var timeline = AudioTimeline()
    /// Seconds on the meeting clock.
    private(set) var position = 0.0
    private(set) var playing = false
    /// The audio is there but this Mac wouldn't start playing it.
    private(set) var failed = false
    /// The turn at `position`, as an index into `segments`.
    private(set) var turn: Int?
    /// Counts the times the user chose where to listen, so the transcript can return there.
    private(set) var jumps = 0
    @ObservationIgnored private var focusedJump = 0

    func takeKeyboardRequest() -> Bool {
        guard focusedJump != jumps else { return false }
        focusedJump = jumps
        return true
    }

    /// A turn another part of the app asked the reader to show, such as one an answer cites.
    private(set) var spotlight: Int?
    /// Counts those requests, so asking for the same turn twice shows it twice.
    private(set) var reveals = 0
    var speed: Float {
        didSet {
            guard speed != oldValue else { return }
            UserDefaults.standard.set(speed, forKey: Self.speedKey)
            if playing { start(from: current()) }
        }
    }
    /// Set by the library while Quilla is recording or starting to: playing a meeting then would be heard in the new one.
    var held = false {
        didSet { if held { pause() } }
    }
    @ObservationIgnored var segments: [Transcript.Segment] = [] {
        didSet {
            reach = AudioTimeline.reach(of: segments)
            locate()
        }
    }
    @ObservationIgnored private var reach: [Int] = []

    private(set) var dir: URL?
    private let measure: @Sendable (URL) async -> AudioTimeline
    private let open: @MainActor (URL) -> (any AudioVoice)?
    @ObservationIgnored private var voices: [Int: any AudioVoice] = [:]
    @ObservationIgnored private var active: [(clip: AudioTimeline.Clip, voice: any AudioVoice)] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var wanted: (dir: URL, turn: Int, time: Double)?
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var placed = false

    var available: Bool { !timeline.clips.isEmpty }

    init(measure: @escaping @Sendable (URL) async -> AudioTimeline, open: @escaping @MainActor (URL) -> (any AudioVoice)?) {
        self.measure = measure
        self.open = open
        let saved = UserDefaults.standard.float(forKey: Self.speedKey)
        speed = Self.speeds.contains(saved) ? saved : 1
    }

    /// Point the player at a meeting folder, or at nothing. Stops whatever was playing.
    func load(_ folder: URL?) async {
        clear()
        dir = folder
        guard let folder else { return }
        loading = true
        arrive()
        let measured = await measure(folder)
        guard dir == folder else { return }
        timeline = measured
        loading = false
        arrive()
    }

    /// Bring a turn of a meeting into view and mark it. The meeting may be open
    /// already or still opening; with audio, listening will start from there.
    func reveal(turn: Int, at startMs: Int, in folder: URL) {
        wanted = (folder, turn, Double(max(0, startMs)) / 1000)
        arrive()
    }

    private func arrive() {
        guard let wanted, wanted.dir == dir else { return }
        spotlight = wanted.turn
        reveals += 1
        guard !loading else { return }
        self.wanted = nil
        guard available else { return }
        placed = true
        let time = min(wanted.time, timeline.duration)
        if playing { start(from: time) } else { move(to: time) }
    }

    /// Let go of a meeting the reader has left, unless another has loaded since.
    func unload(_ folder: URL) {
        guard dir == folder else { return }
        clear()
        dir = nil
    }

    private func clear() {
        halt()
        voices = [:]
        timeline = AudioTimeline()
        failed = false
        loading = false
        placed = false
        if spotlight != nil { spotlight = nil }
        if jumps != 0 { jumps = 0 }
        focusedJump = 0
        move(to: 0)
    }

    func toggle() {
        if playing { pause() } else { play() }
    }

    func play() {
        guard available, !playing, !held else { return }
        chose()
        start(from: position >= timeline.duration - 0.05 ? 0 : position)
    }

    /// Start listening at a moment in the meeting, as from a transcript turn.
    func play(from time: Double) {
        guard available else { return }
        chose()
        let time = min(max(0, time), timeline.duration)
        if held { move(to: time) } else { start(from: time) }
    }

    func pause() {
        guard playing else { return }
        let time = current()
        halt()
        move(to: time)
    }

    func seek(to time: Double) {
        guard available else { return }
        chose()
        let time = min(max(0, time), timeline.duration)
        if playing { start(from: time) } else { move(to: time) }
    }

    func skip(_ seconds: Double) {
        seek(to: (playing ? current() : position) + seconds)
    }

    /// Follow the audio: called ten times a second while playing.
    func tick() {
        guard playing else { return }
        let time = current()
        if active.contains(where: { $0.voice.isPlaying }) {
            move(to: time)
        } else if let next = timeline.resume(at: active.map(\.clip.start).filter({ $0 > time + 0.01 }).min()
                                             ?? active.map(\.clip.end).max() ?? time) {
            start(from: next)
        } else {
            halt()
            move(to: timeline.duration)
        }
    }

    private func chose() {
        jumps += 1
        placed = true
        if spotlight != nil { spotlight = nil }
    }

    private func current() -> Double {
        let heard = active.filter { $0.voice.isPlaying && $0.clip.start <= position + 0.3 }
            .map { $0.clip.start + $0.voice.currentTime }.max()
        return min(max(position, heard ?? position), timeline.duration)
    }

    private func start(from time: Double) {
        halt()
        guard !held else { return }
        guard let dir, let begin = timeline.resume(at: time) else {
            move(to: timeline.duration)
            return
        }
        move(to: begin)
        var clock: TimeInterval?
        for cue in timeline.cues(from: begin) {
            let clip = timeline.clips[cue.clip]
            guard let voice = voices[cue.clip] ?? open(dir.appendingPathComponent(clip.file)) else { continue }
            voices[cue.clip] = voice
            let now = clock ?? voice.deviceCurrentTime
            clock = now
            voice.rate = speed
            voice.currentTime = cue.at
            if voice.play(atTime: now + 0.05 + cue.delay / Double(speed)) {
                active.append((clip, voice))
            }
        }
        failed = active.isEmpty
        guard !failed else { return }
        playing = true
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func halt() {
        timer?.invalidate()
        timer = nil
        for entry in active { entry.voice.pause() }
        active = []
        if playing { playing = false }
    }

    private func move(to time: Double) {
        if position != time { position = time }
        locate()
    }

    private func locate() {
        let found = placed ? AudioTimeline.turn(at: Int(position * 1000), in: segments, reach: reach) : nil
        if turn != found { turn = found }
    }
}
