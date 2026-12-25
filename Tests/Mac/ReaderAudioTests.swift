import Foundation
import Testing
@testable import quill
#if canImport(AppKit)
import AppKit
import SwiftUI
#endif

private final class FakeVoice: AudioVoice {
    let length: Double
    var currentTime = 0.0
    var rate: Float = 1
    var isPlaying = false
    var deviceCurrentTime = 100.0
    var startsAt = 0.0
    var works = true

    init(_ length: Double) { self.length = length }

    func play(atTime time: TimeInterval) -> Bool {
        guard works else { return false }
        startsAt = time
        isPlaying = true
        return true
    }

    func pause() { isPlaying = false }

    /// Let `seconds` of device time pass.
    func advance(_ seconds: Double) {
        deviceCurrentTime += seconds
        guard isPlaying, deviceCurrentTime > startsAt else { return }
        currentTime += min(seconds, deviceCurrentTime - startsAt) * Double(rate)
        if currentTime >= length {
            currentTime = 0
            isPlaying = false
        }
    }
}

@MainActor private final class Deck {
    final class Opened {
        var voices: [String: FakeVoice] = [:]
        var order: [String] = []
    }

    private let log = Opened()
    let player: MeetingPlayer
    let dir = URL(fileURLWithPath: "/tmp/quilla-reader-audio-fixture", isDirectory: true)
    var voices: [String: FakeVoice] { log.voices }
    var opened: [String] { log.order }

    init(_ tracks: [(file: String, speaker: String, offsetMs: Int)], lengths: [String: Double], broken: Set<String> = []) async {
        let timeline = AudioTimeline(tracks: tracks) { lengths[$0] }
        player = MeetingPlayer(measure: { _ in timeline }, open: { [log] url in
            guard let length = lengths[url.lastPathComponent] else { return nil }
            let voice = FakeVoice(length)
            voice.works = !broken.contains(url.lastPathComponent)
            log.voices[url.lastPathComponent] = voice
            log.order.append(url.lastPathComponent)
            return voice
        })
        await player.load(dir)
    }

    func run(_ seconds: Double) {
        for _ in 0..<Int((seconds * 10).rounded()) {
            for voice in voices.values { voice.advance(0.1) }
            player.tick()
        }
    }
}

private let twoLegs: [(file: String, speaker: String, offsetMs: Int)] = [
    ("mic.caf", "me", 0), ("mic.r1.caf", "me", 600_000),
    ("system.caf", "them", 120), ("system.r1.caf", "them", 600_200),
]
private let twoLegLengths = ["mic.caf": 60.0, "system.caf": 60.5, "mic.r1.caf": 30.0, "system.r1.caf": 29.0]

@Test func audioTimelinePlacesEveryLegOnTheMeetingClock() {
    let timeline = AudioTimeline(tracks: twoLegs + [("gone.caf", "them", 5), ("empty.caf", "me", 9)]) {
        $0 == "empty.caf" ? 0 : twoLegLengths[$0]
    }
    #expect(timeline.clips.map(\.file) == ["mic.caf", "system.caf", "mic.r1.caf", "system.r1.caf"])
    #expect(timeline.missing == ["gone.caf", "empty.caf"])
    #expect(timeline.duration == 630)
    #expect(timeline.resume(at: 0) == 0)
    #expect(timeline.resume(at: 60.3) == 60.3)
    #expect(timeline.resume(at: 61) == 600)
    #expect(timeline.resume(at: 629.5) == 629.5)
    #expect(timeline.resume(at: 630) == nil)
    #expect(timeline.cues(from: 0) == [.init(clip: 0, at: 0, delay: 0), .init(clip: 1, at: 0, delay: 0.12)])
    #expect(timeline.cues(from: 30) == [.init(clip: 0, at: 30, delay: 0), .init(clip: 1, at: 29.88, delay: 0)])
    #expect(timeline.cues(from: 60.2).map(\.clip) == [1])
    #expect(timeline.cues(from: 600).map(\.clip) == [2, 3])
    #expect(AudioTimeline().duration == 0 && AudioTimeline().resume(at: 0) == nil && AudioTimeline().cues(from: 0).isEmpty)
    let early = AudioTimeline(tracks: [("mic.caf", "me", -40)]) { _ in 3 }
    #expect(early.clips.first?.start == 0)
    let odd = AudioTimeline(tracks: [("far.caf", "me", Int.max), ("blip.caf", "me", 0), ("endless.caf", "them", 0), ("mic.caf", "me", 500)]) {
        ["far.caf": 3, "blip.caf": 0.02, "endless.caf": .infinity, "mic.caf": 3][$0]
    }
    #expect(odd.clips.map(\.file) == ["mic.caf"] && odd.missing == ["far.caf", "blip.caf", "endless.caf"] && odd.duration == 3.5)
}

@Test func currentTurnPrefersSpeechStillInProgress() {
    func turn(_ start: Int, _ end: Int) -> Transcript.Segment {
        .init(speaker: "me", start_ms: start, end_ms: end, text: "words")
    }
    let segments = [turn(1000, 9000), turn(3000, 4000), turn(12000, 15000)]
    #expect(AudioTimeline.turn(at: 0, in: segments) == nil)
    #expect(AudioTimeline.turn(at: 1000, in: segments) == 0)
    #expect(AudioTimeline.turn(at: 3500, in: segments) == 1)
    #expect(AudioTimeline.turn(at: 5000, in: segments) == 0)
    #expect(AudioTimeline.turn(at: 10000, in: segments) == 1)
    #expect(AudioTimeline.turn(at: 99000, in: segments) == 2)
    #expect(AudioTimeline.turn(at: 5, in: []) == nil)
    let long = (0..<6000).map { turn($0 * 1000, $0 * 1000 + 900) }
    #expect(AudioTimeline.turn(at: 4_321_500, in: long) == 4321)
    // One long turn under twenty short interjections is still the one being spoken between them.
    let monologue = [turn(0, 100_000)] + (1...20).map { turn($0 * 4000, $0 * 4000 + 1000) } + [turn(101_000, 102_000)]
    #expect(AudioTimeline.turn(at: 80_500, in: monologue) == 20)
    #expect(AudioTimeline.turn(at: 83_000, in: monologue) == 0)
    #expect(AudioTimeline.turn(at: 100_500, in: monologue) == 20)
    #expect(AudioTimeline.turn(at: 101_500, in: monologue) == 21)
}

@MainActor @Test func playerKeepsTracksTogetherAndSkipsTheSilenceBetweenLegs() async {
    let deck = await Deck(twoLegs, lengths: twoLegLengths)
    let player = deck.player
    #expect(player.available && !player.playing && player.position == 0 && player.turn == nil)
    #expect(deck.opened.isEmpty)
    player.segments = [.init(speaker: "me", start_ms: 0, end_ms: 4000, text: "a"),
                       .init(speaker: "them", start_ms: 5000, end_ms: 9000, text: "b"),
                       .init(speaker: "me", start_ms: 601_000, end_ms: 604_000, text: "c")]
    #expect(player.turn == nil)
    player.speed = 1
    player.play()
    #expect(player.playing && player.turn == 0 && deck.opened == ["mic.caf", "system.caf"])
    let mic = deck.voices["mic.caf"]!, system = deck.voices["system.caf"]!
    #expect(abs(system.startsAt - mic.startsAt - 0.12) < 0.0001)
    deck.run(6)
    #expect(abs(player.position - 5.95) < 0.11 && player.turn == 1)
    player.pause()
    let paused = player.position
    #expect(!player.playing && !mic.isPlaying && !system.isPlaying)
    deck.run(2)
    #expect(player.position == paused)
    player.seek(to: 58)
    #expect(!player.playing && player.position == 58)
    player.toggle()
    #expect(player.playing && abs(mic.currentTime - 58) < 0.0001 && abs(system.currentTime - 57.88) < 0.0001)
    deck.run(3.5)
    #expect(player.playing && player.position >= 600 && player.position < 601.2)
    #expect(deck.opened == ["mic.caf", "system.caf", "mic.r1.caf", "system.r1.caf"])
    deck.run(1.5)
    #expect(player.turn == 2)
    deck.run(31)
    #expect(!player.playing && player.position == 630)
    player.play()
    #expect(player.playing && player.position == 0)
    player.skip(-15)
    #expect(player.position == 0)
    player.skip(700)
    #expect(!player.playing && player.position == 630)
}

@MainActor @Test func playerSpeedTurnsAndFailures() async {
    let deck = await Deck([("mic.caf", "me", 0), ("system.caf", "them", 0)], lengths: ["mic.caf": 40, "system.caf": 40])
    let player = deck.player
    player.speed = 2
    player.play(from: 10)
    #expect(player.jumps == 1 && deck.voices.values.allSatisfy { $0.rate == 2 && $0.currentTime == 10 })
    deck.run(5)
    #expect(abs(player.position - 19.9) < 0.21)
    player.speed = 1.5
    #expect(player.playing && deck.voices.values.allSatisfy { $0.rate == 1.5 })
    #expect(UserDefaults.standard.float(forKey: "reader.playbackSpeed") == 1.5)
    player.speed = 1
    player.play(from: 39)
    deck.run(2)
    #expect(!player.playing && player.position == 40)
    await player.load(URL(fileURLWithPath: "/tmp/quilla-reader-audio-other", isDirectory: true))
    #expect(player.position == 0 && player.jumps == 0 && player.available)
    player.unload(deck.dir)
    #expect(player.available)
    player.unload(URL(fileURLWithPath: "/tmp/quilla-reader-audio-other", isDirectory: true))
    #expect(!player.available)
    player.play()
    #expect(!player.playing)

    let silent = await Deck([("mic.caf", "me", 0)], lengths: ["mic.caf": 5], broken: ["mic.caf"])
    silent.player.play()
    #expect(!silent.player.playing && silent.player.failed)
    let half = await Deck([("mic.caf", "me", 0), ("system.caf", "them", 0)],
                          lengths: ["mic.caf": 5, "system.caf": 5], broken: ["system.caf"])
    half.player.play()
    #expect(half.player.playing && !half.player.failed)
    half.run(6)
    #expect(!half.player.playing && half.player.position == 5)
}

@Test func findStepsThroughMatchingTurnsAndVoicesKeepTheirColours() {
    func turn(_ speaker: String, _ text: String) -> Transcript.Segment {
        .init(speaker: speaker, start_ms: 0, end_ms: 1, text: text)
    }
    let segments = [turn("me", "Can we walk through the courtyard?"), turn("Speaker 1", "We measured it yesterday."),
                    turn("Lee", "That keeps the projector clear."), turn("me", "Great, the café terrace too."),
                    turn("Speaker 1", "Dusk works."), turn("them", "Agreed.")]
    #expect(TranscriptFind.matches("", in: segments).isEmpty)
    #expect(TranscriptFind.matches("the", in: segments) == [0, 2, 3, 5])
    #expect(TranscriptFind.matches("CAFE", in: segments) == [3])
    #expect(TranscriptFind.matches("speaker 1", in: segments) == [1, 4])
    #expect(TranscriptFind.matches("you", in: segments) == [0, 3])
    #expect(TranscriptFind.matches("zebra", in: segments).isEmpty)
    #expect(TranscriptFind.voices(in: segments) == ["Speaker 1": 0, "Lee": 1, "them": 2])
    #expect(TranscriptFind.voices(in: []).isEmpty)
}

@Test func findStaysQuickOnAThreeHourTranscript() {
    let words = ["We measured it yesterday and the screen fits along the brick wall with a wide aisle.",
                 "That also keeps the projector out of the tree canopy. I can check the sight lines on Thursday.",
                 "Great. Let’s hold the first two rows for accessible seating. What about timing?"]
    let segments: [Transcript.Segment] = (0..<6000).map {
        .init(speaker: ["me", "Speaker 1", "Speaker 2", "Lee"][$0 % 4], start_ms: $0 * 1800, end_ms: $0 * 1800 + 1500, text: words[$0 % 3])
    }
    let clock = ContinuousClock()
    var found = 0, voices = 0, turn = 0
    let finding = clock.measure { for _ in 0..<10 { found = TranscriptFind.matches("sight lines", in: segments).count } }
    let colouring = clock.measure { for _ in 0..<10 { voices = TranscriptFind.voices(in: segments).count } }
    let reach = AudioTimeline.reach(of: segments)
    let locating = clock.measure {
        for ms in stride(from: 0, to: 10_800_000, by: 100) { turn = AudioTimeline.turn(at: ms, in: segments, reach: reach) ?? 0 }
    }
    print("find: 6000 turns, one keystroke \(finding / 10), speaker colours \(colouring / 10), 3 hours of playback ticks \(locating)")
    #expect(found == 2000 && voices == 3 && turn == 5999)
    #expect(finding < .seconds(2) && colouring < .seconds(1) && locating < .seconds(2))
}

@MainActor @Test func playbackKeyboardRequestSurvivesMountButNotRemountOrMeetingChange() async {
    let deck = await Deck([("mic.caf", "me", 0)], lengths: ["mic.caf": 40])
    let player = deck.player
    #expect(!player.takeKeyboardRequest())
    player.seek(to: 5)
    #expect(player.takeKeyboardRequest())
    #expect(!player.takeKeyboardRequest())
    player.reveal(turn: 1, at: 8_000, in: deck.dir)
    #expect(!player.takeKeyboardRequest())
    player.play(from: 12)
    player.skip(10)
    #expect(player.takeKeyboardRequest())
    #expect(!player.takeKeyboardRequest())
    player.seek(to: 3)
    await player.load(deck.dir.appendingPathComponent("other"))
    #expect(!player.takeKeyboardRequest())
    player.seek(to: 5)
    #expect(player.takeKeyboardRequest())
}

@MainActor @Test func revealMarksATurnWhetherOrNotTheMeetingHasOpened() async {
    let segments: [Transcript.Segment] = (0..<20).map {
        .init(speaker: $0.isMultiple(of: 2) ? "me" : "them", start_ms: $0 * 2000, end_ms: $0 * 2000 + 1500, text: "turn")
    }
    let deck = await Deck([("mic.caf", "me", 0)], lengths: ["mic.caf": 40])
    let player = deck.player
    player.segments = segments
    #expect(player.spotlight == nil && player.reveals == 0)
    player.reveal(turn: 7, at: 14_000, in: deck.dir)
    #expect(player.spotlight == 7 && player.reveals == 1 && player.position == 14 && player.turn == 7)
    #expect(player.jumps == 0 && !player.playing && deck.opened.isEmpty)
    player.reveal(turn: 7, at: 14_000, in: deck.dir)
    #expect(player.reveals == 2)
    player.play()
    #expect(player.spotlight == nil && player.playing && deck.voices["mic.caf"]?.currentTime == 14)
    player.reveal(turn: 3, at: 6_000, in: deck.dir)
    #expect(player.playing && player.position == 6 && deck.voices["mic.caf"]?.currentTime == 6 && player.spotlight == 3)
    player.pause()

    let other = URL(fileURLWithPath: "/tmp/quilla-reader-audio-next", isDirectory: true)
    player.reveal(turn: 9, at: 18_000, in: other)
    #expect(player.spotlight == 3 && player.position == 6)
    await player.load(other)
    player.segments = segments
    #expect(player.spotlight == 9 && player.position == 18 && player.turn == 9 && player.jumps == 0)
    await player.load(deck.dir)
    #expect(player.spotlight == nil && player.position == 0 && player.turn == nil)

    let silent = MeetingPlayer(measure: { _ in AudioTimeline() }, open: { _ in nil })
    await silent.load(other)
    silent.reveal(turn: 4, at: 8_000, in: other)
    #expect(silent.spotlight == 4 && silent.reveals == 1 && silent.position == 0 && silent.turn == nil && !silent.available)
    silent.unload(other)
    #expect(silent.spotlight == nil)
}

#if canImport(AppKit)
private func contents(_ dir: URL) throws -> [String: Data] {
    var files = [String: Data]()
    for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
        let url = dir.appendingPathComponent(name)
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular else { continue }
        let stamp = (info[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        files[name] = try Data(contentsOf: url) + Data("\(stamp)".utf8)
    }
    return files
}

@MainActor @Test func recordedTracksPlayFromTheFolderWithoutBeingChanged() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning", meet: true)
    try fixture.tone("mic.caf", in: dir, seconds: 3)
    try fixture.tone("system.caf", in: dir, seconds: 3.5, hertz: 330)
    try fixture.tone("mic.r1.caf", in: dir, seconds: 2)
    try Data("not audio".utf8).write(to: dir.appendingPathComponent("system.r1.caf"))
    let outside = fixture.root.appendingPathComponent("outside.caf")
    try FileManager.default.copyItem(at: dir.appendingPathComponent("mic.caf"), to: outside)
    try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("linked.caf"), withDestinationURL: outside)
    try fixture.tracks(in: dir, mic: ["mic.caf", "mic.r1.caf", "linked.caf"],
                       system: ["system.caf", "system.r1.caf", "../outside.caf", "absent.caf"],
                       micOffsets: [0, 600_000, 0], systemOffsets: [120, 600_200, 0, 0])
    let before = try contents(dir)

    let timeline = await MeetingAudio.timeline(in: dir)
    #expect(timeline.clips.map(\.file) == ["mic.caf", "system.caf", "mic.r1.caf"])
    #expect(timeline.clips.map(\.speaker) == ["me", "them", "me"])
    #expect(timeline.clips.map(\.start) == [0, 0.12, 600])
    #expect(zip(timeline.clips.map(\.duration), [3, 3.5, 2]).allSatisfy { abs($0 - $1) < 0.01 })
    #expect(Set(timeline.missing) == ["linked.caf", "system.r1.caf", "../outside.caf", "absent.caf"])
    #expect(MeetingAudio.voice(dir.appendingPathComponent("system.r1.caf")) == nil)
    #expect(MeetingAudio.voice(dir.appendingPathComponent("linked.caf")) == nil)
    #expect(MeetingAudio.voice(dir.appendingPathComponent("mic.caf")) != nil)
    #expect(MeetingAudio.track("", in: dir) == nil && MeetingAudio.track(".hidden", in: dir) == nil)

    let player = MeetingPlayer.forRecordings()
    await player.load(dir)
    #expect(player.available && abs(player.timeline.duration - 602) < 0.01)
    player.seek(to: 2)
    #expect(player.position == 2 && !player.playing)
    player.play()
    #expect(player.playing != player.failed)
    await player.load(nil)
    #expect(!player.available)
    #expect(try contents(dir) == before)

    let empty = try fixture.add("No audio kept", 2)
    #expect(await MeetingAudio.timeline(in: empty) == AudioTimeline())
    #expect(await MeetingAudio.timeline(in: fixture.root.appendingPathComponent("nowhere")) == AudioTimeline())
}

@MainActor @Test func startingARecordingStopsPlaybackWithNoWindowOpen() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning")
    try fixture.tone("mic.caf", in: dir, seconds: 3)
    try fixture.tracks(in: dir, mic: ["mic.caf"], system: [], micOffsets: [0], systemOffsets: [])
    let library = MeetingLibrary(root: fixture.root)
    let player = library.player
    await player.load(dir)
    #expect(player.available && !player.held)
    player.play()
    library.startingDir = fixture.root.appendingPathComponent("next")
    #expect(player.held && !player.playing)
    player.play()
    player.play(from: 1)
    player.skip(1)
    player.speed = player.speed == 2 ? 1 : 2
    player.tick()
    #expect(!player.playing && player.position <= 3)
    library.startingDir = nil
    #expect(!player.held)
    library.started(LocalMeeting(id: fixture.root.appendingPathComponent("next"), started: fixture.now, duration: 0, meet: false), stream: nil)
    #expect(player.held && !player.playing)
    library.stopped(processing: false)
    #expect(!player.held)
    player.speed = 1
}

@MainActor @Test func playbackMenuFollowsThePlayerOnScreen() async throws {
    _ = NSApplication.shared
    let deck = await Deck([("mic.caf", "me", 0)], lengths: ["mic.caf": 40])
    let commands = PlaybackCommands()
    let bar = NSMenu()
    bar.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = NSMenu(title: "Edit")
    bar.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = NSMenu(title: "Window")
    commands.install(for: deck.player, in: bar)
    commands.install(for: deck.player, in: bar)
    #expect(bar.items.map(\.title) == ["Edit", "Playback", "Window"])
    let items = commands.menu.items
    #expect(items.prefix(3).map(\.keyEquivalent) == ["p", "\u{F702}", "\u{F703}"])
    #expect(items.prefix(3).allSatisfy { $0.keyEquivalentModifierMask == [.command, .option] && $0.target === commands })
    let play = try #require(items[0].action), forward = try #require(items[2].action), back = try #require(items[1].action)
    _ = commands.perform(play)
    #expect(deck.player.playing)
    _ = commands.perform(forward)
    _ = commands.perform(forward)
    _ = commands.perform(back)
    #expect(deck.player.position == 10)
    let speeds = try #require(items.last?.submenu?.items)
    #expect(speeds.map(\.title).first == "1×" && speeds.count == MeetingPlayer.speeds.count)
    _ = commands.perform(try #require(speeds[2].action), with: speeds[2])
    #expect(deck.player.speed == 1.5)
    deck.player.speed = 1
    _ = commands.perform(play)
    #expect(!deck.player.playing)
}
@MainActor @Test func readerShowsPlayback() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let dir = try fixture.add("Courtyard cinema planning", meet: true)
    try fixture.save(turns, in: dir)
    try summary.write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    try fixture.tone("mic.caf", in: dir, seconds: 56)
    try fixture.tone("system.caf", in: dir, seconds: 55.5, hertz: 330)
    try fixture.tracks(in: dir, mic: ["mic.caf"], system: ["system.caf"], micOffsets: [0], systemOffsets: [120])
    _ = try fixture.add("Wayfinding and signage", 3, 22)
    _ = try fixture.add("Weekly studio sync", 7, 45)
    let library = MeetingLibrary(root: fixture.root)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 800),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    let view = NSHostingView(rootView: LibraryView(library: library))
    view.sizingOptions = []
    window.contentView = view
    window.orderFront(nil)
    defer { window.close() }
    func settle(_ ready: () -> Bool) async throws {
        for _ in 0..<200 where !ready() {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(ready())
    }
    func render(_ name: String, dark: Bool = false, small: Bool = false) async throws {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(small ? NSSize(width: 800, height: 540) : NSSize(width: 1120, height: 800))
        try await Task.sleep(for: .milliseconds(450))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }
    library.refresh()
    let player = library.player
    try await settle { player.available && library.document?.summary == summary }
    #expect(player.dir == dir && abs(player.timeline.duration - 56) < 0.01 && player.turn == nil)
    try await render("playback-summary-light")
    library.showTranscript = true
    try await render("playback-transcript-idle-dark", dark: true)
    player.seek(to: 33)
    try await settle { player.turn == 2 }
    try await render("playback-transcript-light")
    try await render("playback-transcript-dark", dark: true)
    try await render("playback-compact-light", small: true)
    library.find = "the"
    try await render("find-steps-light")
    try await render("find-steps-dark", dark: true, small: true)
    library.find = "no such words"
    try await render("find-none-light", small: true)
    library.find = ""
    player.reveal(turn: 4, at: 49_000, in: dir)
    try await settle { player.turn == 4 && player.spotlight == 4 }
    #expect(player.position == 49 && !player.playing)
    library.startingDir = fixture.root.appendingPathComponent("starting")
    try await settle { player.held }
    try await render("playback-held-dark", dark: true, small: true)
    library.startingDir = nil
    try await settle { !player.held }
    let other = try #require(library.results.last?.id)
    library.select(other)
    try await settle { player.dir == other && !player.available && library.document != nil }
    #expect(player.position == 0 && player.turn == nil)
    try await render("playback-none-light", small: true)
}
#endif
