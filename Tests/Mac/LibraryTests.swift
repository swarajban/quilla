import AppKit
import SwiftUI
import Testing
@testable import quill

private let summary = """
## Summary
We’re opening the east courtyard for a **three-night pilot** in June. The first run will pair a short film with a conversation, with space for 80 people under the plane trees.

## Decisions
- **Keep the screen low.** Use a freestanding frame on the brick wall side, leaving the garden entrance open.
- Start at dusk rather than a fixed time. Doors open 45 minutes before the screening.
- Reserve the first two rows for accessible seating and offer captions on all three nights.

## Next steps
- **Ari** will confirm projector availability and run a sound check on Thursday.
- **Lee** will bring two poster directions to the next review.
- **Jo** will check the rain plan with the gallery before tickets go live.
"""

private let turns: [Transcript.Segment] = [
    .init(speaker: "me", start_ms: 9000, end_ms: 16200,
          text: "Can we walk through the courtyard setup? I want to keep a clear path from the gate to the garden."),
    .init(speaker: "Speaker 1", start_ms: 18600, end_ms: 28900,
          text: "We measured it yesterday. If the screen sits along the brick wall, we can fit eighty chairs and still have a wide aisle.", voice: 1),
    .init(speaker: "Speaker 2", start_ms: 31000, end_ms: 38900,
          text: "That also keeps the projector out of the tree canopy. I can check the sight lines on Thursday.", voice: 2),
    .init(speaker: "me", start_ms: 41000, end_ms: 46300,
          text: "Great. Let’s hold the first two rows for accessible seating. What about timing?"),
    .init(speaker: "Speaker 1", start_ms: 49000, end_ms: 55000,
          text: "I’d start at dusk and open the gates forty-five minutes before the film.", voice: 1)
]

private struct Fixtures {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let now = Calendar.current.date(bySettingHour: 16, minute: 30, second: 0, of: Date())!

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func add(_ title: String, _ hours: Int = 0, _ minutes: Int = 34, meet: Bool = false) throws -> URL {
        let date = now.addingTimeInterval(-Double(hours) * 3600)
        let dir = root.appendingPathComponent(RecordingSession.folderBase(for: title, at: date), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let meta: [String: Any] = ["started": ISO8601DateFormatter().string(from: date),
                                   "duration_seconds": minutes * 60, "google_meet": meet]
        try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
        return dir
    }

    func save(_ segments: [Transcript.Segment], in dir: URL) throws {
        try Transcript(engine: "fixture", model: "fixture", created_at: "", segments: segments, meetTrackCount: 2)
            .write(to: dir)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

@Test func loginAndSingleInstance() throws {
    #expect(Run.startsHidden(background: true, arguments: ["quill"], parent: 100))
    #expect(Run.startsHidden(background: false, arguments: ["quill", "run"], parent: 1))
    #expect(!Run.startsHidden(background: false, arguments: ["quill"], parent: 1))
    #expect(!Run.startsHidden(background: false, arguments: ["quill", "run"], parent: 100))
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let path = fixture.root.appendingPathComponent("test.lock")
    var lock = try RecorderLock(at: path)
    #expect(lock != nil)
    #expect(try RecorderLock(at: path) == nil)
    lock = nil
    #expect(try RecorderLock(at: path) != nil)
}

@Test func longHistoryAndTranscript() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    for i in 1...250 { _ = try fixture.add("Archive \(i)", i) }
    let dir = try fixture.add("Café review", meet: true)
    let alias = fixture.root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: dir)
    let list = try await LocalMeeting.scan(fixture.root)
    #expect(list.count == 251)
    #expect(list.first?.id == dir)
    #expect(try await LocalMeeting.search(list, for: "cafe")[dir] == .title)
    let missing = await LocalMeeting.document(dir)
    #expect(!missing.hasTranscript && missing.summary.isEmpty)
    let long = Array(repeating: turns[0], count: 5000) + [turns[2]]
    try fixture.save(long, in: dir)
    #expect(try await LocalMeeting.search(list, for: "SPEAKER 2")[dir] == .transcript)
    #expect(try await LocalMeeting.search(list, for: "canopy")[dir] == .transcript)
    try summary.write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    #expect(try await LocalMeeting.search(list, for: "rain plan")[dir] == .summary)
    try Data("broken".utf8).write(to: dir.appendingPathComponent("transcript.json"))
    let broken = await LocalMeeting.document(dir)
    #expect(!broken.hasTranscript && !broken.summary.isEmpty)
}

@MainActor private func eventually(_ ready: () -> Bool) async throws {
    for _ in 0..<200 {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(ready())
}

@MainActor @Test func meetingLifecycle() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let library = MeetingLibrary(root: fixture.root)
    library.refresh()
    try await eventually { !library.loading }
    #expect(library.selected == nil)
    let first = try fixture.add("First", 1)
    let second = try fixture.add("Second", meet: true)
    library.refresh()
    try await eventually { library.selection == second && library.document != nil }
    library.select(first)
    library.started(LocalMeeting(id: second, started: fixture.now, duration: 0, meet: true), stream: "live")
    #expect(library.isLive && library.transcriptVisible)
    library.select(first)
    #expect(!library.isLive && library.live != nil)
    library.select(second)
    library.stopped(processing: true)
    try await eventually { library.document != nil }
    #expect(library.selection == second && library.processing.contains(second.lastPathComponent))
    try fixture.save(turns, in: second)
    library.outputChanged(second.lastPathComponent)
    try await eventually { library.transcriptVisible }
    library.showTranscript = true
    try summary.write(to: second.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    library.outputChanged(second.lastPathComponent)
    try await eventually { library.document?.summary == summary }
    #expect(library.transcriptVisible)
    library.query = "garden"
    library.query = "canopy"
    library.openFirstResult()
    try await eventually { !library.searching }
    #expect(library.results.map(\.id) == [second])
    library.select(second, fromSearch: true)
    #expect(library.find == "canopy" && library.transcriptVisible)
    #expect(library.copyText.contains("[0:31] Speaker 2:") && library.copyText.contains("[0:09] me:"))
    library.query = ""
    library.move(1)
    #expect(library.selection == first)
    library.move(-1)
    #expect(library.selection == second)
    library.select(first)
    try await eventually { library.document != nil }
    #expect(library.find.isEmpty && library.document?.transcript == nil)
    library.query = "canopy"
    library.openFirstResult()
    try await eventually { library.selection == second && library.find == "canopy" }
}

@MainActor @Test func nativeWindow() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.finishLaunching()
    #expect(app.activationPolicy() == .regular)
    let library = MeetingLibrary(root: fixture.root)
    let delegate = MacApplication(library: library, background: true)
    delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    #expect(delegate.window == nil)
    delegate.showLibrary()
    let window = try #require(delegate.window)
    let view = try #require(window.contentView)
    func snapshot(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output.appendingPathComponent("\(name).png"))
    }
    func render(_ name: String, dark: Bool = false, small: Bool = false) async throws {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(small ? NSSize(width: 800, height: 540) : NSSize(width: 1120, height: 800))
        try await Task.sleep(for: .milliseconds(450))
        try snapshot(view, name: name)
        if !small, let frame = view.superview {
            try snapshot(frame, name: "\(name)-window")
        }
    }
    try await eventually { !library.loading }
    try await render("empty")
    var recordRequests = 0
    library.record = { recordRequests += 1 }
    let item = try #require(app.mainMenu?.item(withTitle: "File")?.submenu?.item(withTitle: "Start or Stop Recording"))
    let command = try #require(item.action)
    #expect(app.sendAction(command, to: item.target, from: item))
    #expect(recordRequests == 1)
    let options = RecordingPrompt.Options()
    options.name = "Courtyard production call"
    options.meet = true
    let prompt = RecordingPrompt(options: options, names: ["Studio sync"], inputs: [], canSeparate: true,
                                 processing: "Audio goes to xAI for transcription. xAI receives the transcript for a summary.")
    let promptView = NSHostingView(rootView: prompt)
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    panel.contentView = promptView
    panel.setContentSize(promptView.fittingSize)
    panel.orderFront(nil)
    try await Task.sleep(for: .milliseconds(300))
    try snapshot(promptView, name: "record")
    panel.orderOut(nil)
    let dir = try fixture.add("Courtyard cinema planning", meet: true)
    try fixture.save(turns, in: dir)
    try summary.write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    _ = try fixture.add("Wayfinding and signage", 3, 22)
    _ = try fixture.add("Weekly studio sync", 7, 45)
    _ = try fixture.add("Exhibition walkthrough", 25, 58)
    _ = try fixture.add("Poster series critique", 29, 36)
    _ = try fixture.add("Field notes waterfront", 49, 28)
    _ = try fixture.add("Summer programme review", 53, 62)
    _ = try fixture.add("Materials library", 73, 12)
    library.refresh()
    try await eventually { library.document?.summary == summary }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    library.copyContent(to: board)
    #expect(board.string(forType: .string) == summary)
    library.copied = false
    try await render("light")
    try await render("dark", dark: true)
    if ProcessInfo.processInfo.environment["QUILL_POINTER_RUNNER"] == "github-hosted" {
        try await checkPointers(window, library: library) { try snapshot(view, name: $0) }
    }
    try await render("compact", small: true)
    let find = try #require(app.mainMenu?.item(withTitle: "Edit")?.submenu?.item(withTitle: "Find in Transcript"))
    let action = try #require(find.action)
    #expect(app.sendAction(action, to: find.target, from: find))
    #expect(library.transcriptVisible)
    library.find = "projector"
    try await render("find", dark: true)
    library.copyContent(to: board)
    #expect(board.string(forType: .string) == library.copyText)
    let live = try fixture.add("Courtyard production call", -1, meet: true)
    library.started(LocalMeeting(id: live, started: fixture.now, duration: 0, meet: true), stream: "live")
    library.live?.elapsed = "0:58"
    library.live?.segments = turns
    try await render("active")
    window.performClose(nil)
    #expect(!window.isVisible && library.isLive && !delegate.applicationShouldTerminateAfterLastWindowClosed(app))
    _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
    #expect(window.isVisible && delegate.window === window && library.isLive)
    library.stopped(processing: true)
    try await eventually { library.selected?.id == live && library.document != nil }
    try await render("processing", small: true)
    library.processing.removeAll()
    try fixture.save(Array(repeating: turns, count: 1000).flatMap { $0 }, in: live)
    library.outputChanged(live.lastPathComponent)
    try await eventually { library.segments.count == 5000 }
    try await render("long-transcript", dark: true, small: true)
    library.find = "sight lines"
    try await render("long-filtered", small: true)
    let interruption = CaptureMarker(revision: UUID(), started: Date(), leg: 1, meet: true)
    try interruption.begin(in: dir)
    try Data("partial".utf8).write(to: dir.appendingPathComponent(interruption.mic))
    library.select(dir)
    library.refresh()
    try await eventually { library.selected?.interrupted == true && library.document?.summary == summary }
    try await render("interrupted-resume", small: true)
    let first = try RecordingSession(root: fixture.root, name: "Sound check", policy: .recordOnly, summary: .disabled)
    try Data("partial".utf8).write(to: first.dir.appendingPathComponent("system.caf"))
    library.refresh()
    try await eventually { library.results.contains { $0.id == first.dir } }
    library.select(first.dir)
    try await eventually { library.document != nil }
    try await render("interrupted", dark: true)
    delegate.prepareToQuit = { false }
    #expect(delegate.applicationShouldTerminate(app) == .terminateLater)
    delegate.prepareToQuit = { true }
    #expect(delegate.applicationShouldTerminate(app) == .terminateNow)
    window.close()
}

@MainActor private func checkPointers(_ window: NSWindow, library: MeetingLibrary,
                                     snapshot: (String) throws -> Void) async throws {
    let app = NSApplication.shared
    let view = try #require(window.contentView)
    let screen = try #require(NSScreen.screens.first)
    let original = NSEvent.mouseLocation
    let pointerEvents: NSEvent.EventTypeMask = [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate]
    func warp(_ p: NSPoint) {
        CGWarpMouseCursorPosition(CGPoint(x: p.x, y: screen.frame.maxY - p.y))
    }
    defer { warp(original) }
    func settle() async throws {
        for _ in 0..<6 {
            while let event = app.nextEvent(matching: pointerEvents, until: .distantPast, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func check(_ control: String, hand: Bool) {
        let cursor = NSCursor.current
        print("Pointer at \(control): \(cursor), active=\(app.isActive), key=\(window.isKeyWindow)")
        #expect((cursor == NSCursor.pointingHand) == hand, "\(control)")
    }
    func move(_ control: String, _ x: CGFloat, _ y: CGFloat, hand: Bool = true) async throws {
        let location = NSPoint(x: x, y: view.bounds.height - y)
        warp(window.convertPoint(toScreen: location))
        let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 0, pressure: 0))
        window.sendEvent(event)
        try await settle()
        check(control, hand: hand)
    }
    window.makeKeyAndOrderFront(nil)
    try await settle()
    for dark in [false, true] {
        let mode = dark ? "dark" : "light"
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await move("Summary icon", 369, 204)
        try snapshot("hover-summary-selected-\(mode)")
        try await move("Transcript padding", 514, 187)
        try snapshot("hover-transcript-\(mode)")
        try await move("Transcript label", 525, 204)
        library.showTranscript = true
        try await settle()
        check("Transcript selected", hand: true)
        try await move("Summary label", 411, 204)
        try snapshot("hover-summary-\(mode)")
        library.showTranscript = false
        try await move("Space between tabs", 459, 204, hand: false)
    }
    try await move("Copy", 1028, 204)
    try await move("Meeting title", 462, 106, hand: false)
    try await move("Record", 110, 116)
    library.readOnly = true
    try await settle()
    check("Disabled Record", hand: false)
    library.readOnly = false
    try await settle()
    check("Enabled Record", hand: true)
    try await move("Search", 110, 166, hand: false)
    try await move("Meeting row", 115, 310)
    library.select(library.results.last?.id)
    try await settle()
    try await move("Scrolled meeting row", 120, 560)
    library.select(library.results.first?.id)
    try await move("Outside window", -10, 300, hand: false)
    try await eventually { library.document?.summary == summary }
}
