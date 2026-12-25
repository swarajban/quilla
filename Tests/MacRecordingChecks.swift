import AppKit
@testable import quill

@main @MainActor
final class MacRecordingChecks {
    private let controller: AppController
    private let delegate: MacApplication
    private let window: NSWindow
    private enum Route: String, CaseIterable {
        case library, statusMenu, meetingHint, file, fileReturn, cancel, escape, enter, twice, now, prompt
    }
    private var panels: [NSWindow] { NSApp.windows.filter { $0.identifier == RecordingStart.identifier && $0.isVisible } }
    private var prompts: [NSWindow] { NSApp.windows.filter { $0.identifier == MeetingPrompt.identifier && $0.isVisible } }

    static func main() {
        guard ProcessInfo.processInfo.environment["QUILL_RECORD_RUNNER"] == "github-hosted",
              !FileManager.default.fileExists(atPath: Config.path.path) else { exit(1) }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: root.path, contents: Data()) else { exit(1) }
        Task {
            do {
                try await MacRecordingChecks(blockedRoot: root).exercise()
                try FileManager.default.removeItem(at: root)
                exit(0)
            } catch {
                print(error)
                exit(1)
            }
        }
        app.run()
        exit(1)
    }

    /// Says where the keyboard went whenever the start panel loses it.
    @objc private func resignedKey(_ note: Notification) {
        guard let window = note.object as? NSWindow, window.identifier == RecordingStart.identifier else { return }
        print("start panel resigned key; key window now "
            + "\(NSApp.keyWindow?.identifier?.rawValue ?? NSApp.keyWindow?.title ?? "none"), panel visible=\(window.isVisible)")
    }

    init(blockedRoot: URL) {
        controller = AppController(root: blockedRoot, ready: true)
        delegate = MacApplication(library: controller.library, background: true)
        NSApp.delegate = delegate
        delegate.installMenus()
        delegate.showLibrary()
        window = delegate.window!
        window.setContentSize(NSSize(width: 960, height: 640))
        window.center()
        NotificationCenter.default.addObserver(self, selector: #selector(resignedKey(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
    }

    func click(_ window: NSWindow, x: CGFloat, y: CGFloat) {
        let point = NSPoint(x: x, y: y)
        let screen = window.convertPoint(toScreen: point)
        CGWarpMouseCursorPosition(NSPoint(x: screen.x, y: NSScreen.screens[0].frame.maxY - screen.y))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: false)
        }
    }

    private func waitFor(_ message: String, until ready: () -> Bool) async throws {
        for _ in 0..<60 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        fatalError(message)
    }

    private func key(_ code: UInt16, _ characters: String, in window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        NSApp.postEvent(event, atStart: false)
    }

    private func choose(_ title: String) {
        let menu = NSApp.mainMenu!.item(withTitle: "File")!.submenu!
        menu.update()
        precondition(menu.item(withTitle: title)!.isEnabled, "\(title) is disabled")
        menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
    }

    private func exercise() async throws {
        let library = controller.library
        try await waitFor("Library work did not settle") { !library.busy("probe") }
        let hold = ActiveCaptures.begin(library.root.appendingPathComponent("probe", isDirectory: true))
        precondition(library.busy("probe") && !library.busy("other"))
        hold.end()
        precondition(!library.busy("probe"))
        for route in Route.allCases {
            delegate.showLibrary()
            try await waitFor("Library not ready") {
                window.isKeyWindow && NSApp.isActive && !library.loading && !library.starting
                    && panels.isEmpty && NSApp.modalWindow == nil
            }
            try await Task.sleep(for: .milliseconds(300))
            library.failure = nil
            switch route {
            case .statusMenu, .meetingHint:
                controller.menuBar.setMeetingHint(route == .meetingHint)
                let item = controller.menuBar.toggleItem
                item.menu!.performActionForItem(at: item.menu!.index(of: item))
            case .file, .fileReturn, .twice:
                choose("Start or Stop Recording")
            case .prompt:
                // The detector's question: a panel that is never key. One
                // real click on Record must start at once, with no start panel.
                let previous = MeetingPrompts.enabled
                defer { MeetingPrompts.enabled = previous }
                MeetingPrompts.enabled = false
                controller.askAboutMeeting("Zoom")
                precondition(prompts.isEmpty)
                MeetingPrompts.enabled = true
                controller.askAboutMeeting("Zoom")
                try await waitFor("prompt: not shown") { prompts.count == 1 }
                try await Task.sleep(for: .milliseconds(600))
                precondition(!prompts[0].isKeyWindow && window.isKeyWindow)
                click(prompts[0], x: 78, y: 23)
                try await waitFor("prompt: no start attempt") { library.failure != nil }
                precondition(prompts.isEmpty && panels.isEmpty && !library.starting && library.live == nil)
                precondition(library.failure?.hasPrefix("Recording couldn’t start.") == true)
                print("prompt: Record in the meeting prompt reached the blocked folder; prompt closed")
                controller.dismissMeetingAsk()
                continue
            case .now:
                choose("Start Recording Now")
                try await waitFor("now: no start attempt") { library.failure != nil }
                precondition(panels.isEmpty && !library.starting && library.live == nil)
                precondition(library.failure?.hasPrefix("Recording couldn’t start.") == true)
                print("now: reached blocked folder without a panel; library displays failure")
                continue
            case .library, .cancel, .escape, .enter:
                click(window, x: 110, y: window.contentView!.bounds.height - 116)
            }
            try await waitFor("\(route): no focused panel") {
                panels.count == 1 && panels[0].isKeyWindow && panels[0].firstResponder is NSTextView
            }
            precondition(NSApp.modalWindow == nil, "\(route): the panel must not run a modal session")
            let panel = panels[0]
            print("\(route): shown, panel key=\(panel.isKeyWindow) app active=\(NSApp.isActive)")
            let editor = panel.firstResponder as! NSTextView
            editor.insertText("Studio meeting", replacementRange: editor.selectedRange())
            print("\(route): key panel with focused name field, no modal session")
            // Act at a person's pace: the menu that opened the panel is still
            // finishing its highlight, and the panel has only just been shown.
            try await Task.sleep(for: .milliseconds(600))
            print("\(route): before acting, panel key=\(panel.isKeyWindow) app active=\(NSApp.isActive) "
                + "key window=\(NSApp.keyWindow?.identifier?.rawValue ?? NSApp.keyWindow?.title ?? "none")")
            precondition(panel.isKeyWindow && panel.firstResponder is NSTextView, "\(route): the panel lost the keyboard")
            switch route {
            case .enter, .fileReturn:
                key(36, "\r", in: panel)
            case .escape:
                key(53, "\u{1b}", in: panel)
            case .cancel:
                click(panel, x: panel.frame.width - 190, y: 40)
            case .twice:
                // Well after the panel opened, the user turns to the library:
                // the panel lets go of the keyboard and does not grab it back.
                try await Task.sleep(for: .milliseconds(400))
                window.makeKeyAndOrderFront(nil)
                try await waitFor("twice: library did not come forward") { window.isKeyWindow }
                choose("Start or Stop Recording")
                try await waitFor("twice: panel did not return") {
                    panels.count == 1 && panel.isKeyWindow && panel.firstResponder is NSTextView
                }
                precondition(panels[0] === panel && (panel.firstResponder as? NSTextView)?.string == "Studio meeting")
                print("twice: the same panel came forward with its text")
                try await Task.sleep(for: .milliseconds(600))
                click(panel, x: panel.frame.width - 85, y: 40)
            default:
                click(panel, x: panel.frame.width - 85, y: 40)
            }
            for _ in 0..<40 where !panels.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            if !panels.isEmpty {
                print("\(route): STILL OPEN. panel key=\(panel.isKeyWindow) app active=\(NSApp.isActive) "
                    + "key window=\(NSApp.keyWindow?.identifier?.rawValue ?? NSApp.keyWindow?.title ?? "none") "
                    + "first responder=\(String(describing: panel.firstResponder)) mouse=\(NSEvent.mouseLocation) "
                    + "panel frame=\(panel.frame) modal=\(NSApp.modalWindow != nil)")
                fatalError("\(route): panel did not close")
            }
            try await Task.sleep(for: .milliseconds(200))
            precondition(!library.starting && library.live == nil)
            if route == .cancel || route == .escape {
                precondition(library.failure == nil)
                print("\(route): returned without starting")
            } else {
                precondition(library.failure?.hasPrefix("Recording couldn’t start.") == true)
                print("\(route): reached blocked folder; library displays failure")
            }
        }
    }
}
