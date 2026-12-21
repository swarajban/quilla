import AppKit
@testable import quill

@main @MainActor
struct MacPointerChecks {
    enum Failure: Error { case unexpectedPointers([String]) }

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
        for (index, name) in ["Wayfinding and signage", "Weekly studio sync", "Exhibition walkthrough",
                              "Poster series critique", "Field notes waterfront", "Summer programme review",
                              "Materials library", "Volunteer briefing", "Lighting review"].enumerated() {
            _ = try fixture.add(name, 6 * (index + 1))
        }
        let library = MeetingLibrary(root: fixture.root)
        let delegate = MacApplication(library: library, background: true)
        NSApp.delegate = delegate
        defer { delegate.window?.close() }
        delegate.showLibrary()
        let window = delegate.window!
        let view = window.contentView!
        window.setContentSize(NSSize(width: 960, height: 650))
        window.center()
        window.acceptsMouseMovedEvents = true
        try await Task.sleep(for: .seconds(1))
        print("Window \(window.frame), active=\(NSApp.isActive), key=\(window.isKeyWindow)")
        let original = NSEvent.mouseLocation
        func warp(_ p: NSPoint) {
            CGWarpMouseCursorPosition(CGPoint(x: p.x, y: NSScreen.screens[0].frame.maxY - p.y))
        }
        defer { warp(original) }
        var failures: [String] = []
        func check(_ name: String, hand: Bool) {
            let cursor = NSCursor.current
            let matches = (cursor == .pointingHand) == hand
            print("\(name): \(matches ? "pass" : "FAIL") hand=\(cursor == .pointingHand) arrow=\(cursor == .arrow) text=\(cursor == .iBeam)")
            if !matches { failures.append(name) }
        }
        func move(_ name: String, _ x: CGFloat, _ y: CGFloat, hand: Bool = true) async throws {
            let location = NSPoint(x: x, y: view.bounds.height - y)
            warp(window.convertPoint(toScreen: location))
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
            NSApp.postEvent(event, atStart: false)
            try await Task.sleep(for: .milliseconds(200))
            check(name, hand: hand)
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
            try await move("Space between tabs", 394, 204, hand: false)
            try snapshot("idle-\(mode)")
            try await move("Summary icon", 304, 204)
            try snapshot("hover-summary-selected-\(mode)")
            try await move("Transcript padding", 449, 187)
            try snapshot("hover-transcript-\(mode)")
            try await move("Transcript label", 460, 204)
            library.showTranscript = true
            try await Task.sleep(for: .milliseconds(200))
            check("Transcript selected", hand: true)
            try await move("Summary label", 346, 204)
            try snapshot("hover-summary-\(mode)")
            library.showTranscript = false
        }
        try await move("Copy", 895, 204)
        try await move("Meeting title", 452, 106, hand: false)
        try await move("Record", 110, 116)
        library.readOnly = true
        try await Task.sleep(for: .milliseconds(200))
        check("Disabled Record", hand: false)
        library.readOnly = false
        try await Task.sleep(for: .milliseconds(200))
        check("Enabled Record", hand: true)
        try await move("Search", 110, 166, hand: false)
        try await move("Meeting row", 115, 310)
        library.select(library.results.last?.id)
        try await Task.sleep(for: .milliseconds(300))
        try await move("Scrolled meeting row", 120, 560)
        try await move("Outside window", -16, 300, hand: false)
        if !failures.isEmpty { throw Failure.unexpectedPointers(failures) }
    }
}
