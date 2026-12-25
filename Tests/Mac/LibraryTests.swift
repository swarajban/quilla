import AppKit
import SwiftUI
import Testing
@testable import quill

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
    panel.appearance = NSAppearance(named: .aqua)
    panel.orderFront(nil)
    try await Task.sleep(for: .milliseconds(300))
    try snapshot(promptView, name: "record")
    panel.appearance = NSAppearance(named: .darkAqua)
    try await Task.sleep(for: .milliseconds(300))
    try snapshot(promptView, name: "record-dark")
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
    try await render("compact", small: true)
    let file = try #require(app.mainMenu?.item(withTitle: "File")?.submenu)
    let pin = try #require(file.items.first { $0.action.map { NSStringFromSelector($0) } == "pin" })
    let pinAction = try #require(pin.action)
    #expect(delegate.validateMenuItem(pin) && pin.title == "Pin Meeting")
    #expect(app.sendAction(pinAction, to: pin.target, from: pin))
    #expect(library.selected?.pinned == true && library.sections.first?.title == "Pinned")
    #expect(delegate.validateMenuItem(pin) && pin.title == "Unpin Meeting")
    #expect(app.sendAction(pinAction, to: pin.target, from: pin))
    #expect(library.selected?.pinned == false && library.sections.first?.title == "Today")
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(MeetingSidecar.user).path))
    for title in ["Rename Meeting…", "Show in Finder", "Move to Trash…"] {
        let item = try #require(file.item(withTitle: title))
        #expect(delegate.validateMenuItem(item))
    }
    #expect(app.helpMenu?.title == "Help" && app.mainMenu?.items.last?.title == "Help")
    let views = try #require(app.mainMenu?.item(withTitle: "View")?.submenu)
    let asSummary = try #require(views.item(withTitle: "Summary")), asTranscript = try #require(views.item(withTitle: "Transcript"))
    #expect(asTranscript.keyEquivalent == "2" && asTranscript.keyEquivalentModifierMask == [.command, .option])
    let transcriptAction = try #require(asTranscript.action), summaryAction = try #require(asSummary.action)
    #expect(app.sendAction(transcriptAction, to: asTranscript.target, from: asTranscript))
    _ = delegate.validateMenuItem(asTranscript)
    _ = delegate.validateMenuItem(asSummary)
    #expect(library.transcriptVisible && asTranscript.state == .on && asSummary.state == .off)
    #expect(app.sendAction(summaryAction, to: asSummary.target, from: asSummary))
    _ = delegate.validateMenuItem(asSummary)
    #expect(!library.transcriptVisible && asSummary.state == .on)
    library.showTranscript = nil
    let asActions = try #require(views.item(withTitle: "Action Items"))
    let actionsAction = try #require(asActions.action)
    try await eventually { !library.actionItems.isEmpty }
    #expect(delegate.validateMenuItem(asActions) && asActions.state == .off && library.actionItems.count == 3)
    #expect(app.sendAction(actionsAction, to: asActions.target, from: asActions) && library.showingActions)
    #expect(delegate.validateMenuItem(asActions) && asActions.state == .on)
    #expect(app.sendAction(summaryAction, to: asSummary.target, from: asSummary) && !library.showingActions)
    library.showTranscript = nil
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
    let go = try #require(app.mainMenu?.item(withTitle: "Edit")?.submenu?.item(withTitle: "Go to Meeting or Command…"))
    let goAction = try #require(go.action)
    #expect(go.keyEquivalent == "k" && !delegate.palette.isOpen)
    #expect(app.sendAction(goAction, to: go.target, from: go) && delegate.palette.isOpen)
    #expect(delegate.palette.items.contains { $0.id == "action.settings" })
    #expect(delegate.palette.items.contains { $0.kind == .meeting })
    delegate.palette.query = "trash"
    #expect(delegate.palette.items.first?.id == "action.trash")
    delegate.palette.query = "stop rec"
    #expect(delegate.palette.items.isEmpty)
    #expect(app.sendAction(goAction, to: go.target, from: go) && !delegate.palette.isOpen)
    delegate.prepareToQuit = { false }
    #expect(delegate.applicationShouldTerminate(app) == .terminateLater)
    delegate.prepareToQuit = { true }
    #expect(delegate.applicationShouldTerminate(app) == .terminateNow)
    window.close()
}
