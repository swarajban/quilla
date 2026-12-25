import SwiftUI

extension MeetingLibrary {
    func copyContent(to pasteboard: NSPasteboard = .general) {
        let text = copyText
        guard !text.isEmpty else { return }
        pasteboard.clearContents()
        copied = pasteboard.setString(text, forType: .string)
    }
}

final class RecorderLock {
    private let fd: Int32

    init?(at url: URL = FileManager.default.temporaryDirectory.appendingPathComponent("quill.lock")) throws {
        let handle = open(url.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard handle >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(handle)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        fd = handle
    }

    deinit { close(fd) }
}

@MainActor
final class MacApplication: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    static let reopen = Notification.Name("com.swarajban.quill.showLibrary")
    let library: MeetingLibrary
    let background: Bool
    private(set) var window: NSWindow?
    var prepareToQuit: () -> Bool = { true }
    var openSettings: () -> Void = {}

    init(library: MeetingLibrary, background: Bool) {
        self.library = library
        self.background = background
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        let defaults = UserDefaults.standard, key = "Quilla.library.selection"
        if defaults.string(forKey: "\(key).root") == library.root.path { library.restoring = defaults.string(forKey: key) }
        library.remember = { [root = library.root.path] folder in
            defaults.set(folder, forKey: key)
            defaults.set(root, forKey: "\(key).root")
        }
        NotificationCenter.default.addObserver(self, selector: #selector(dayChanged(_:)), name: .NSCalendarDayChanged, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(requestedOpen(_:)), name: Self.reopen, object: nil)
        if !background { showLibrary() }
    }

    @objc private func requestedOpen(_ notification: Notification) { showLibrary() }

    /// Posted off the main thread: "Today" and "Yesterday" in the sidebar need regrouping.
    @objc private nonisolated func dayChanged(_ notification: Notification) {
        Task { @MainActor in library.regroup() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showLibrary()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToQuit() ? .terminateNow : .terminateLater
    }

    @objc func showLibrary() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "Quilla"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            let view = NSHostingView(rootView: LibraryView(library: library))
            view.sizingOptions = []
            window.contentView = view
            window.contentMinSize = NSSize(width: 800, height: 540)
            window.center()
            window.setFrameAutosaveName("Quilla.library")
            self.window = window
        }
        library.refresh()
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggle() { library.record() }
    @objc func showSettings() { openSettings() }
    @objc private func recordings() { library.openFolder() }
    @objc private func copyContent() { library.copyContent() }
    @objc private func rename() {
        if window?.isKeyWindow != true { showLibrary() }
        library.renaming = past?.id
    }
    @objc private func pin() {
        guard let past else { return }
        library.setPinned(past.id, !past.pinned)
    }
    @objc private func reveal() {
        guard let meeting = library.selected else { return }
        NSWorkspace.shared.activateFileViewerSelecting([meeting.id])
    }
    @objc private func trash() {
        if window?.isKeyWindow != true { showLibrary() }
        library.trashing = past
    }
    /// The selected meeting when it is a finished one in the list, which is what Rename, Pin and Trash act on.
    private var past: LocalMeeting? { library.isLive ? nil : library.selected }
    @objc private func previous() { library.move(-1) }
    @objc private func nextMeeting() { library.move(1) }
    @objc private func search() {
        if window?.isKeyWindow != true { showLibrary() }
        library.focusSearch = true
    }
    @objc private func find() {
        if window?.isKeyWindow != true { showLibrary() }
        library.showTranscript = true
        library.focusFind = true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggle): return !library.readOnly && !library.starting && NSApp.modalWindow == nil
        case #selector(find), #selector(reveal): return library.selected != nil
        case #selector(rename): return past != nil
        case #selector(pin):
            item.title = past?.pinned == true ? "Unpin Meeting" : "Pin Meeting"
            return past != nil
        case #selector(trash):
            // While a field is being typed in, ⌘⌫ belongs to the text.
            return !(window?.firstResponder is NSText) && past.map { library.trashBlocker($0) == nil } ?? false
        case #selector(copyContent):
            return window?.isKeyWindow == true && (library.transcriptVisible
                ? !library.segments.isEmpty : library.document?.summary.isEmpty == false)
        default: return true
        }
    }

    func installMenus() {
        let bar = NSMenu()
        func section(_ name: String) -> NSMenu {
            let menu = NSMenu(title: name)
            bar.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let app = section("Quilla")
        app.addItem(withTitle: "About Quilla", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Quilla", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Quilla", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = section("File")
        file.addItem(withTitle: "Show Meetings", action: #selector(showLibrary), keyEquivalent: "1").target = self
        file.addItem(withTitle: "Start or Stop Recording", action: #selector(toggle), keyEquivalent: "r").target = self
        file.addItem(withTitle: "Open Recordings Folder", action: #selector(recordings), keyEquivalent: "o").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "Rename Meeting…", action: #selector(rename), keyEquivalent: "").target = self
        let pinning = file.addItem(withTitle: "Pin Meeting", action: #selector(pin), keyEquivalent: "p")
        pinning.keyEquivalentModifierMask = [.command, .shift]
        pinning.target = self
        let revealing = file.addItem(withTitle: "Show in Finder", action: #selector(reveal), keyEquivalent: "r")
        revealing.keyEquivalentModifierMask = [.command, .shift]
        revealing.target = self
        file.addItem(withTitle: "Move to Trash…", action: #selector(trash), keyEquivalent: "\u{8}").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = section("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let copy = edit.addItem(withTitle: "Copy Summary or Transcript", action: #selector(copyContent), keyEquivalent: "c")
        copy.keyEquivalentModifierMask = [.command, .shift]
        copy.target = self
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Search Meetings", action: #selector(search), keyEquivalent: "k").target = self
        edit.addItem(withTitle: "Find in Transcript", action: #selector(find), keyEquivalent: "f").target = self
        let windows = section("Window")
        windows.addItem(withTitle: "Previous Meeting", action: #selector(previous), keyEquivalent: "[").target = self
        windows.addItem(withTitle: "Next Meeting", action: #selector(nextMeeting), keyEquivalent: "]").target = self
        windows.addItem(.separator())
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }
}
