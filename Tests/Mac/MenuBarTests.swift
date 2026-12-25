import AppKit
import Testing
import UserNotifications
@testable import quill

@Test func notificationClicksOpenTheMeetingTheyAreAbout() {
    let click = UNNotificationDefaultActionIdentifier
    #expect(Notify.response(action: click, category: "", values: [:], handlers: []) == .openLibrary)
    #expect(Notify.response(action: click, category: "", values: ["meeting": "/recordings/2026-08-06-1430-studio-sync"], handlers: [])
        == .openMeeting(URL(fileURLWithPath: "/recordings/2026-08-06-1430-studio-sync", isDirectory: true)))
    #expect(Notify.response(action: click, category: "", values: ["meeting": "relative"], handlers: []) == .openLibrary)
    #expect(Notify.response(action: click, category: "calendar", values: [:], handlers: ["open:calendar"]) == .handler("open:calendar"))
    #expect(Notify.response(action: "record", category: "calendar", values: [:], handlers: ["record"]) == .handler("record"))
    #expect(Notify.response(action: "record", category: "calendar", values: [:], handlers: []) == .nothing)
    #expect(Notify.response(action: UNNotificationDismissActionIdentifier, category: "", values: ["meeting": "/a"], handlers: []) == .nothing)
}

@Test func notesReadyNamesTheMeetingByItsDisplayedTitle() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let named = root.appendingPathComponent("2026-08-06-1430-studio-sync", isDirectory: true)
    let unnamed = root.appendingPathComponent("2026-08-06-1430", isDirectory: true)
    for dir in [named, unnamed] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    #expect(Notify.title(of: named) == "Studio sync")
    try Data(#"{"started":"2026-08-06T14:30:00Z","duration_seconds":60}"#.utf8).write(to: unnamed.appendingPathComponent("meta.json"))
    let started = try #require(ISO8601DateFormatter().date(from: "2026-08-06T14:30:00Z"))
    #expect(Notify.title(of: unnamed) == "Meeting at \(started.formatted(date: .omitted, time: .shortened))")
    try Data(#"{"title":"Private calendar subject"}"#.utf8).write(to: unnamed.appendingPathComponent("context.json"))
    #expect(MeetingTitle.resolve(in: unnamed, started: started).source == .calendar)
    #expect(Notify.title(of: unnamed) == "Meeting at \(started.formatted(date: .omitted, time: .shortened))")
    try Data(#"{"title":"Courtyard pilot review"}"#.utf8).write(to: named.appendingPathComponent("user.json"))
    #expect(Notify.title(of: named) == "Courtyard pilot review")
}

@Test func completionBannerOnlyPromisesNotesForTheCurrentRecording() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let revision = UUID().uuidString
    try Data("{\"recordingRevision\":\"\(revision)\"}".utf8).write(to: dir.appendingPathComponent("meta.json"))
    #expect(Notify.completionTitle(in: dir) == "Transcript ready")
    try Data("Courtyard".utf8).write(to: dir.appendingPathComponent("summary.md"))
    for id in [UUID().uuidString, revision] {
        let data = try JSONEncoder().encode(["recordingRevision": id, "summary": "Courtyard"])
        try data.write(to: dir.appendingPathComponent("summary.json"))
        #expect(Notify.completionTitle(in: dir) == (id == revision ? "Notes ready" : "Transcript ready"))
    }
}

@MainActor @Test func statusMenuFollowsTheRecorder() throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    _ = NSApplication.shared
    let bar = MenuBarController()
    let menu = try #require(bar.toggleItem.menu)
    func titles() -> [String] { menu.items.filter { !$0.isHidden && !$0.isSeparatorItem && $0.view == nil }.map(\.title) }
    func item(_ title: String) -> NSMenuItem? { menu.items.first { $0.title == title } }
    let levels = try #require(menu.items.compactMap { $0.view as? LevelsView }.first)
    let levelsItem = try #require(menu.items.first { $0.view === levels })

    #expect(titles().first == "Ready to record" && bar.toggleItem.title == "Start recording…" && bar.toggleItem.isEnabled)
    #expect(item("Start recording now")?.isHidden == false && levelsItem.isHidden)

    bar.show(RecorderStatus(phase: .starting))
    #expect(titles().first?.hasPrefix("Starting") == true && !bar.toggleItem.isEnabled)
    #expect(item("Start recording now")?.isHidden == true)

    bar.show(RecorderStatus(phase: .recording(seconds: 754), pipeline: .transcribing("Studio sync", queued: 0), stream: "live"))
    #expect(Array(titles().prefix(3)) == ["Recording · 12:34", "Transcribing Studio sync", "Transcribing live"])
    #expect(bar.toggleItem.title == "Stop recording" && bar.toggleItem.isEnabled && !levelsItem.isHidden)
    #expect(item("Show Time While Recording")?.state == .on)

    #expect(item("Keep Recording")?.isHidden == true)
    bar.show(RecorderStatus(phase: .recording(seconds: 250), stream: "live", quiet: true, stopsIn: 45))
    #expect(titles().contains("No sound for a while · stopping in 0:45") && item("Keep Recording")?.isHidden == false)
    var kept = 0
    bar.onKeepRecording = { kept += 1 }
    menu.performActionForItem(at: menu.indexOfItem(withTitle: "Keep Recording"))
    #expect(kept == 1)

    bar.show(RecorderStatus(phase: .finishing))
    #expect(item("Keep Recording")?.isHidden == true)
    #expect(titles().first == "Saving the recording…" && levelsItem.isHidden)

    bar.show(RecorderStatus(phase: .idle, pipeline: .writingNotes("Studio sync")))
    #expect(Array(titles().prefix(2)) == ["Ready to record", "Writing notes for Studio sync"])
    bar.setMeetingHint(true)
    #expect(bar.toggleItem.title == "Start recording — meeting detected?")
    bar.show(RecorderStatus(phase: .starting))
    #expect(bar.toggleItem.title == "Starting recording…")
    bar.setMeetingHint(false)

    bar.extraItems = { [NSMenuItem(title: "Record the 2:30 event", action: nil, keyEquivalent: "")] }
    bar.menuNeedsUpdate(menu)
    bar.menuNeedsUpdate(menu)
    #expect(menu.items.filter { $0.title == "Record the 2:30 event" }.count == 1)
    let extra = try #require(item("Record the 2:30 event"))
    let settings = try #require(item("Settings…"))
    #expect(menu.index(of: extra) < menu.index(of: settings))
    bar.extraItems = { [] }
    bar.menuNeedsUpdate(menu)
    #expect(item("Record the 2:30 event") == nil)

    bar.show(RecorderStatus(phase: .unavailable))
    #expect(!bar.toggleItem.isEnabled && item("Microphone")?.isHidden == true)

    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    levels.frame = NSRect(x: 0, y: 0, width: 260, height: 50)
    levels.show(microphone: 0.62, system: 0.28)
    #expect(levels.accessibilityLabel() == "Input levels. Microphone has sound. Mac audio has sound.")
    for dark in [false, true] {
        levels.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let bitmap = try #require(levels.bitmapImageRepForCachingDisplay(in: levels.bounds))
        levels.cacheDisplay(in: levels.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("menu-levels-\(dark ? "dark" : "light").png"))
    }
    levels.show(microphone: 0, system: 0)
    #expect(levels.accessibilityLabel() == "Input levels. Microphone is quiet. Mac audio is quiet.")
}

@MainActor @Test func recordingStatusButtonAppearance() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    _ = NSApplication.shared
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let bar = MenuBarController()
    defer { NSStatusBar.system.removeStatusItem(bar.statusItem) }
    guard let button = bar.statusItem.button else { return }
    let states: [(String, RecorderStatus.Phase)] = [
        ("starting", .starting), ("recording", .recording(seconds: 754)), ("saving", .finishing)
    ]
    for (name, phase) in states {
        bar.show(RecorderStatus(phase: phase))
        for dark in [false, true] {
            button.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await Task.sleep(for: .milliseconds(150))
            button.layoutSubtreeIfNeeded()
            guard !button.bounds.isEmpty, let bitmap = button.bitmapImageRepForCachingDisplay(in: button.bounds) else { continue }
            button.cacheDisplay(in: button.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("menu-\(name)-\(dark ? "dark" : "light").png"))
        }
    }
}

@MainActor @Test func globalShortcutMenuShowsTheChoice() throws {
    guard ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] != nil else { return }
    _ = NSApplication.shared
    let bar = MenuBarController()
    let menu = try #require(bar.toggleItem.menu)
    var chosen = RecordShortcut.off
    bar.shortcut = { (chosen, chosen != .controlOptionSpace) }
    bar.onShortcut = { chosen = $0 }
    bar.menuNeedsUpdate(menu)
    let item = try #require(menu.items.first { $0.title == "Global Shortcut" })
    let submenu = try #require(item.submenu)
    #expect(submenu.items.first { $0.state == .on }?.title == "Off")
    let index = try #require(submenu.items.firstIndex { $0.title == "⌃⌥Space" })
    submenu.performActionForItem(at: index)
    #expect(chosen == .controlOptionSpace)
    bar.menuNeedsUpdate(menu)
    #expect(item.title == "Global Shortcut (⌃⌥Space)")
    #expect(submenu.items.first { $0.state == .on }?.title == "⌃⌥Space")
    #expect(submenu.items.last?.title == "⌃⌥Space is in use by another app")
}
