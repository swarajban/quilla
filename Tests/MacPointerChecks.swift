import AppKit
@testable import quill

@main @MainActor
struct MacPointerChecks {
    enum Failure: Error { case inactiveWindow, unexpectedPointers([String]) }

    static func main() {
        let env = ProcessInfo.processInfo.environment
        guard env["QUILL_POINTER_RUNNER"] == "github-hosted", let path = env["QUILL_RENDER_DIR"] else { exit(1) }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task {
            do {
                try await exercise(URL(fileURLWithPath: path))
                exit(0)
            } catch {
                print(error)
                exit(1)
            }
        }
        app.run()
    }

    static func exercise(_ output: URL) async throws {
        let fixture = try Fixtures()
        defer { fixture.clean() }
        let dir = try fixture.add("Courtyard cinema planning", meet: true)
        try fixture.save(turns, in: dir)
        try summary.write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        try fixture.tone("mic.caf", in: dir, seconds: 56)
        try fixture.tone("system.caf", in: dir, seconds: 55.5, hertz: 330)
        try fixture.tracks(in: dir, mic: ["mic.caf"], system: ["system.caf"], micOffsets: [0], systemOffsets: [120])
        for (index, name) in ["Wayfinding and signage", "Weekly studio sync", "Exhibition walkthrough",
                              "Poster series critique", "Field notes waterfront", "Summer programme review",
                              "Materials library", "Volunteer briefing", "Lighting review"].enumerated() {
            _ = try fixture.add(name, 6 * (index + 1))
        }
        let library = MeetingLibrary(root: fixture.root)
        let delegate = MacApplication(library: library, background: true)
        NSApp.delegate = delegate
        delegate.installMenus()
        defer { delegate.window?.close() }
        delegate.showLibrary()
        let window = delegate.window!
        let view = window.contentView!
        window.setContentSize(NSSize(width: 960, height: 640))
        window.center()
        window.acceptsMouseMovedEvents = true
        for _ in 0..<50 {
            if NSApp.isActive, window.isKeyWindow, library.document?.summary == summary { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard NSApp.isActive, window.isKeyWindow, library.document?.summary == summary else {
            throw Failure.inactiveWindow
        }
        let original = NSEvent.mouseLocation
        func warp(_ p: NSPoint) {
            CGWarpMouseCursorPosition(CGPoint(x: p.x, y: NSScreen.screens[0].frame.maxY - p.y))
        }
        defer { warp(original) }
        var failures: [String] = []
        func check(_ name: String, _ expected: NSCursor = .pointingHand) {
            let cursor = NSCursor.current
            let kind = cursor == .pointingHand ? "hand" : cursor == .arrow ? "arrow" : cursor == .iBeam ? "text" : "other"
            print("\(name): \(kind) \(cursor == expected ? "pass" : "FAIL")")
            if cursor != expected { failures.append(name) }
        }
        func move(_ name: String, _ x: CGFloat, _ y: CGFloat, _ expected: NSCursor = .pointingHand) async throws {
            let location = NSPoint(x: x, y: view.bounds.height - y)
            warp(window.convertPoint(toScreen: location))
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
            NSApp.postEvent(event, atStart: false)
            try await Task.sleep(for: .milliseconds(200))
            check(name, expected)
        }
        func snapshot(_ name: String) throws {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let data = bitmap.representation(using: .png, properties: [:])!
            try data.write(to: output.appendingPathComponent("\(name).png"))
        }
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await move("Space between tabs and actions", 630, 175, .arrow)
            try snapshot("idle-\(mode)")
            try await move("Transcript leading padding", 394, 175)
            try await move("Summary icon", 304, 175)
            try snapshot("hover-summary-selected-\(mode)")
            try await move("Summary padding", 292, 159)
            try await move("Transcript padding", 449, 157)
            try snapshot("hover-transcript-\(mode)")
            try await move("Transcript icon", 413, 175)
            try await move("Transcript label", 460, 175)
            library.showTranscript = true
            try await Task.sleep(for: .milliseconds(200))
            check("Transcript selected")
            try snapshot("hover-transcript-selected-\(mode)")
            try await move("Summary label", 346, 175)
            try snapshot("hover-summary-\(mode)")
            library.showTranscript = false
        }
        try await move("Copy", 895, 175)
        try await move("Speakers", 806, 175)
        try await move("Show in Finder", 908, 50)
        try await move("Meeting title", 452, 90, .iBeam)
        try await move("Record", 110, 116)
        library.readOnly = true
        try await Task.sleep(for: .milliseconds(200))
        check("Disabled Record", .arrow)
        library.readOnly = false
        try await Task.sleep(for: .milliseconds(200))
        check("Enabled Record")
        try await move("Search", 110, 166, .iBeam)
        try await move("Meeting row", 115, 330)
        library.select(library.results.last?.id)
        try await Task.sleep(for: .milliseconds(300))
        try await move("Scrolled meeting row", 120, 560)
        try await move("Outside window", -16, 300, .arrow)
        library.select(dir)
        let player = library.player
        for _ in 0..<50 where !(player.available && player.dir == dir) { try await Task.sleep(for: .milliseconds(100)) }
        func expect(_ name: String, _ passed: Bool) {
            let responder = window.firstResponder.map { "\(type(of: $0))" } ?? "none"
            print("\(name): \(passed ? "pass" : "FAIL") (first responder \(responder))")
            if !passed { failures.append(name) }
        }
        func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], plain: String? = nil) async throws {
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.postEvent(NSEvent.keyEvent(
                    with: kind, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: plain ?? characters, isARepeat: false, keyCode: code)!, atStart: false)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        expect("Playback loaded", player.available && player.dir == dir)
        let initialQuery = library.query
        player.seek(to: 5)
        try await Task.sleep(for: .milliseconds(300))
        expect("Choosing a place to listen gives the player the keyboard", player.position == 5 && !(window.firstResponder is NSText))
        try await press(" ", 49)
        expect("Space starts playback", player.jumps == 2 && player.playing != player.failed)
        expect("Space did not edit library search", library.query == initialQuery)
        if player.playing {
            try await press(" ", 49)
            expect("Space pauses playback", !player.playing && player.jumps == 2)
        }
        let place = player.position
        try await press("\u{F703}", 124, [.numericPad, .function])
        expect("Right arrow skips forward", abs(player.position - place - 10) < 0.5)
        try await press("\u{F702}", 123, [.numericPad, .function])
        expect("Left arrow skips back", abs(player.position - place) < 0.5 && player.jumps == 4)
        var jumps = player.jumps
        library.showTranscript = true
        library.focusFind = true
        try await Task.sleep(for: .milliseconds(400))
        try await press("a", 0)
        try await press(" ", 49)
        try await press("b", 11)
        try await press("\u{F702}", 123, [.numericPad, .function])
        expect("Typing in Find is not taken for playback", library.find == "a b" && player.jumps == jumps && !player.playing)
        try await press("π", 35, [.command, .option], plain: "p")
        expect("Option-Command-P plays from anywhere", player.jumps == jumps + 1 && player.playing != player.failed)
        if player.playing {
            try await press("π", 35, [.command, .option], plain: "p")
            expect("Option-Command-P pauses", !player.playing)
        }
        jumps = player.jumps
        try await press("\u{F703}", 124, [.command, .option, .numericPad, .function])
        expect("Option-Command-Right skips from anywhere", player.jumps == jumps + 1 && library.find == "a b")
        player.seek(to: 20)
        try await Task.sleep(for: .milliseconds(300))
        try await press(" ", 49)
        expect("Space plays after choosing a place again", player.jumps == jumps + 3 && library.find == "a b")
        player.pause()
        library.find = ""
        library.showTranscript = false
        if !failures.isEmpty { throw Failure.unexpectedPointers(failures) }
    }
}
