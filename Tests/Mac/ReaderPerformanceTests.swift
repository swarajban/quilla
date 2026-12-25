import AppKit
import SwiftUI
import Testing
@testable import quill

/// The longest the main thread went without running a 2 ms timer: what a
/// person would feel as a hitch while the reader works.
@MainActor private final class Hitch {
    private var last = ContinuousClock.now
    private(set) var worst = Duration.zero
    private var timer: Timer?

    func start() {
        last = .now
        worst = .zero
        let timer = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func beat() {
        let now = ContinuousClock.now
        worst = max(worst, now - last)
        last = now
    }

    func stop() -> Duration {
        beat()
        timer?.invalidate()
        timer = nil
        return worst
    }
}

@MainActor @Test func threeHourTranscriptStaysResponsiveInTheWindow() async throws {
    guard ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] != nil else { return }
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Three hour review", meet: true)
    let words = ["We measured it yesterday and the screen fits along the brick wall with a wide aisle.",
                 "That also keeps the projector out of the tree canopy. I can check the sight lines on Thursday.",
                 "Great. Let’s hold the first two rows for accessible seating. What about timing?"]
    let long: [Transcript.Segment] = (0..<6000).map {
        .init(speaker: ["me", "Speaker 1", "Speaker 2", "Lee"][$0 % 4], start_ms: $0 * 1800, end_ms: $0 * 1800 + 1500, text: words[$0 % 3])
    }
    try fixture.save(long, in: dir)
    try summary.write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    try fixture.tone("mic.caf", in: dir, seconds: 30)
    try fixture.tracks(in: dir, mic: ["mic.caf"], system: [], micOffsets: [0], systemOffsets: [])
    _ = NSApplication.shared
    let library = MeetingLibrary(root: fixture.root)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 800),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let view = NSHostingView(rootView: LibraryView(library: library))
    view.sizingOptions = []
    window.contentView = view
    window.orderFront(nil)
    defer { window.close() }
    library.refresh()
    let player = library.player
    for _ in 0..<400 where !(player.available && library.segments.count == 6000) {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(player.available && library.segments.count == 6000)

    let hitch = Hitch()
    var report = [String]()
    func measure(_ name: String, _ change: () -> Void) async throws -> Duration {
        try await Task.sleep(for: .milliseconds(300))
        hitch.start()
        change()
        for _ in 0..<12 {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        let worst = hitch.stop()
        report.append("\(name) \(worst.formatted(.units(allowed: [.milliseconds], width: .narrow)))")
        return worst
    }
    let opening = try await measure("open transcript") { library.showTranscript = true }
    let typing = try await measure("find keystroke") { library.find = "sight" }
    let more = try await measure("next keystroke") { library.find = "sight lines" }
    let clearing = try await measure("clear find") { library.find = "" }
    let jumping = try await measure("reveal turn 5000") { player.reveal(turn: 5000, at: 9_000_000, in: dir) }
    let seeking = try await measure("seek") { player.seek(to: 12) }
    let closing = try await measure("back to summary") { library.showTranscript = false }
    print("reader hitches, 6000 turns: " + report.joined(separator: ", "))
    #expect(player.spotlight == nil && player.turn != nil)
    for worst in [opening, typing, more, clearing, jumping, seeking, closing] {
        #expect(worst < .seconds(2))
    }
}
