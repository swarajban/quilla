import AppKit
@testable import quill

@main @MainActor
final class MacRecordingChecks {
    private let controller: AppController
    private let delegate: MacApplication
    private let window: NSWindow
    private enum Route: String, CaseIterable { case library, statusMenu, meetingHint, file, cancel, enter }
    private var clicked = false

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

    init(blockedRoot: URL) {
        controller = AppController(root: blockedRoot, ready: true)
        delegate = MacApplication(library: controller.library, background: true)
        NSApp.delegate = delegate
        delegate.installMenus()
        delegate.showLibrary()
        window = delegate.window!
        window.setContentSize(NSSize(width: 960, height: 640))
        window.center()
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

    private func exercise() async throws {
        let library = controller.library
        for route in Route.allCases {
            delegate.showLibrary()
            try await waitFor("Library not ready") {
                window.isKeyWindow && NSApp.isActive && !library.loading && NSApp.modalWindow == nil
            }
            try await Task.sleep(for: .milliseconds(300))
            library.failure = nil
            clicked = false
            let deadline = Date().addingTimeInterval(8)
            let timer = Timer(fire: Date().addingTimeInterval(0.6), interval: 0.3, repeats: true) { [self] _ in
                MainActor.assumeIsolated {
                    guard Date() < deadline else { fatalError("\(route): recording panel did not close") }
                    guard !clicked, let panel = NSApp.modalWindow, panel.isVisible, panel.isKeyWindow,
                          let editor = panel.firstResponder as? NSTextView else { return }
                    clicked = true
                    editor.insertText("Studio meeting", replacementRange: editor.selectedRange())
                    print("\(route): key panel with focused name field")
                    if route == .enter {
                        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
                        NSApp.postEvent(event, atStart: false)
                    } else {
                        click(panel, x: panel.frame.width - (route == .cancel ? 190 : 85), y: 40)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            switch route {
            case .statusMenu, .meetingHint:
                controller.menuBar.setMeetingHint(route == .meetingHint)
                let item = controller.menuBar.toggleItem
                item.menu!.performActionForItem(at: item.menu!.index(of: item))
            case .file:
                let menu = NSApp.mainMenu!.item(withTitle: "File")!.submenu!
                menu.update()
                menu.performActionForItem(at: menu.indexOfItem(withTitle: "Start or Stop Recording"))
            case .library, .cancel, .enter:
                click(window, x: 110, y: window.contentView!.bounds.height - 116)
            }
            try await waitFor("\(route): no focused prompt") { clicked && NSApp.modalWindow == nil }
            precondition(!library.starting && library.live == nil)
            if route == .cancel {
                precondition(library.failure == nil)
                print("Cancel returned without starting")
            } else {
                precondition(library.failure?.hasPrefix("Recording couldn’t start.") == true)
                print("\(route): reached blocked folder; library displays failure")
            }
        }
    }
}
