import AppKit
@testable import quill

@main @MainActor
final class MacRecordingChecks {
    private let controller: AppController
    private let delegate: MacApplication
    private let window: NSWindow
    private var tickCount = 0
    private var clicked = false
    private var failed = false

    static func main() {
        guard ProcessInfo.processInfo.environment["QUILL_RECORD_RUNNER"] == "github-hosted",
              !FileManager.default.fileExists(atPath: Config.path.path) else { exit(1) }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: root.path, contents: Data()) else { exit(1) }
        defer { try? FileManager.default.removeItem(at: root) }
        let checks = MacRecordingChecks(blockedRoot: root)
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated { checks.tick() }
        }
        RunLoop.main.add(timer, forMode: .default)
        RunLoop.main.add(timer, forMode: .modalPanel)
        app.run()
        if checks.failed { exit(1) }
    }

    init(blockedRoot: URL) {
        controller = AppController(root: blockedRoot, ready: true)
        delegate = MacApplication(library: controller.library, background: true)
        NSApp.delegate = delegate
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

    func tick() {
        tickCount += 1
        let step = tickCount % 25
        let route = tickCount / 25
        let library = controller.library
        if route == 3 {
            NSApp.stop(nil)
            return
        }
        switch step {
        case 6:
            guard window.isKeyWindow, NSApp.isActive, !library.starting, library.live == nil,
                  NSApp.modalWindow == nil else { fatalError("Library not ready") }
            library.failure = nil
            clicked = false
            switch route {
            case 0:
                print("Menu bar → Start recording")
                RunLoop.main.perform { [self] in
                    MainActor.assumeIsolated {
                        let item = controller.menuBar.toggleItem
                        item.menu!.performActionForItem(at: item.menu!.index(of: item))
                    }
                }
            case 1:
                print("File → Start or Stop Recording")
                RunLoop.main.perform {
                    MainActor.assumeIsolated {
                        let menu = NSApp.mainMenu!.item(withTitle: "File")!.submenu!
                        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Start or Stop Recording"))
                    }
                }
            default:
                print("Library → Record meeting")
                click(window, x: 110, y: window.contentView!.bounds.height - 116)
            }
        case 11:
            guard let panel = NSApp.modalWindow, panel.isVisible, panel.isKeyWindow else {
                print("FAIL: no key recording panel")
                failed = true
                return
            }
            print("Key panel \(panel.frame.size), field editor: \(panel.firstResponder is NSTextView)")
            clicked = true
            click(panel, x: panel.frame.width - 85, y: 40)
        case 19:
            if NSApp.modalWindow != nil {
                print("FAIL: Start recording left the panel open")
                failed = true
                NSApp.abortModal()
            } else if !clicked || library.failure?.hasPrefix("Recording couldn’t start.") != true {
                print("FAIL: did not reach session construction")
                failed = true
            } else {
                print("Start reached blocked folder; library displays failure")
            }
        default: break
        }
    }
}
