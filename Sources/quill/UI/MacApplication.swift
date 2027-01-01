import SwiftUI

extension MeetingLibrary {
    func copyContent(to pasteboard: NSPasteboard = .general) {
        let text = copyText
        guard !text.isEmpty else { return }
        let rich = transcriptVisible ? MeetingExport.rich(turns: segments) : MeetingExport.rich(markdown: text)
        copied = MeetingExport.copy(text, rich: rich, to: pasteboard)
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

    deinit {
        // Unlock explicitly: a child spawned on another thread can briefly hold a duplicate
        // of this descriptor, and closing ours alone would leave the lock held through it.
        flock(fd, LOCK_UN)
        close(fd)
    }
}

@MainActor
final class MacApplication: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    static let reopen = Notification.Name("com.swarajban.quill.showLibrary")
    let library: MeetingLibrary
    let palette: CommandPalette
    let background: Bool
    private(set) var window: NSWindow?
    var prepareToQuit: () -> Bool = { true }
    var openSettings: () -> Void = {}

    init(library: MeetingLibrary, background: Bool) {
        self.library = library
        self.palette = CommandPalette(library: library)
        self.background = background
        super.init()
        palette.actions = { [weak self] in self?.commands ?? [] }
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
        if !background && !MacPermissions.launchedAtLogin { showLibrary() }
        FirstRunWindow.didLaunch()
    }

    @objc private func requestedOpen(_ notification: Notification) { showLibrary() }

    /// Posted off the main thread: "Today" and "Yesterday" in the sidebar need regrouping.
    @objc private nonisolated func dayChanged(_ notification: Notification) {
        Task { @MainActor in library.regroup() }
    }

    /// Coming back to Quilla, perhaps from Finder: notice folders that were added, removed or renamed there.
    func applicationDidBecomeActive(_ notification: Notification) {
        if window?.isVisible == true { library.refresh(quietly: true) }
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
            let view = NSHostingView(rootView: LibraryView(library: library, palette: palette))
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
    @objc private func recordNow() { library.recordNow() }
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
    private var past: LocalMeeting? { library.isLive || library.showingActions ? nil : library.selected }
    /// The same, when its folder may be written to.
    private var editable: LocalMeeting? { library.readOnly ? nil : past }
    @objc private func showSummary() {
        library.showingActions = false
        library.showTranscript = false
    }
    @objc private func showTranscript() {
        library.showingActions = false
        library.showTranscript = true
    }
    @objc private func showActions() {
        if window?.isKeyWindow != true { showLibrary() }
        library.showingActions = true
    }
    @objc private func previous() { library.move(-1) }
    @objc private func nextMeeting() { library.move(1) }
    @objc private func search() {
        if window?.isKeyWindow != true { showLibrary() }
        palette.close()
        library.focusSearch = true
    }
    @objc private func commandPalette() {
        if window?.isKeyWindow != true { showLibrary() }
        palette.toggle()
    }
    /// What ⌘K offers besides meetings: the menu's actions, each offered exactly when its menu item is enabled.
    private var commands: [PaletteAction] {
        func allows(_ action: Selector) -> Bool {
            validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: ""))
        }
        let library = library
        let recording = library.live != nil
        let pinned = past?.pinned == true
        return [
            PaletteAction(id: "record", title: recording ? "Stop Recording" : "Start Recording",
                          symbol: recording ? "stop.circle" : "record.circle", shortcut: "⌘R", keywords: "record meeting capture",
                          enabled: { [weak self] in self.map { _ in allows(#selector(MacApplication.toggle)) } ?? false },
                          run: {
                              guard library.live == nil else { return library.record() }
                              // As the Record button does: let this action return before the start panel runs its modal loop.
                              RunLoop.main.perform {
                                  MainActor.assumeIsolated {
                                      guard !library.readOnly, !library.starting, library.live == nil else { return }
                                      library.record()
                                  }
                              }
                          }),
            PaletteAction(id: "search", title: "Search Meetings", symbol: "magnifyingglass", shortcut: "⇧⌘F", keywords: "filter",
                          run: { [weak self] in self?.search() }),
            PaletteAction(id: "actions", title: "Show Action Items", symbol: "checklist", shortcut: "⌥⌘3", keywords: "todo tasks next steps",
                          enabled: { !library.actionItems.isEmpty }, run: { [weak self] in self?.showActions() }),
            PaletteAction(id: "find", title: "Find in Transcript", symbol: "text.magnifyingglass", shortcut: "⌘F",
                          enabled: { !library.showingActions && library.selected != nil }, run: { [weak self] in self?.find() }),
            PaletteAction(id: "copy", title: "Copy Summary or Transcript", symbol: "doc.on.doc", shortcut: "⇧⌘C",
                          enabled: { [weak self] in self.map { _ in allows(#selector(MacApplication.copyContent)) } ?? false },
                          run: { library.copyContent() }),
            PaletteAction(id: "rename", title: "Rename Meeting…", symbol: "pencil", keywords: "title",
                          enabled: { [weak self] in self?.editable != nil }, run: { [weak self] in self?.rename() }),
            PaletteAction(id: "pin", title: pinned ? "Unpin Meeting" : "Pin Meeting", symbol: pinned ? "pin.slash" : "pin",
                          shortcut: "⇧⌘P", enabled: { [weak self] in self?.editable != nil }, run: { [weak self] in self?.pin() }),
            PaletteAction(id: "reveal", title: "Show in Finder", symbol: "folder", shortcut: "⇧⌘R", keywords: "reveal files",
                          enabled: { !library.showingActions && library.selected != nil }, run: { [weak self] in self?.reveal() }),
            PaletteAction(id: "trash", title: "Move to Trash…", symbol: "trash", shortcut: "⌘⌫", keywords: "delete remove",
                          enabled: { [weak self] in self?.past.map { library.trashBlocker($0) == nil } ?? false },
                          run: { [weak self] in self?.trash() }),
            PaletteAction(id: "folder", title: "Open Recordings Folder", symbol: "folder.badge.gearshape", shortcut: "⌘O",
                          run: { library.openFolder() }),
            PaletteAction(id: "refresh", title: "Refresh Meetings", symbol: "arrow.clockwise", keywords: "reload rescan",
                          run: { library.refresh() }),
            PaletteAction(id: "reindex", title: "Rebuild Search Index", symbol: "arrow.triangle.2.circlepath",
                          keywords: "reindex repair search", run: { library.rebuildIndex() }),
            PaletteAction(id: "settings", title: "Settings…", symbol: "gearshape", shortcut: "⌘,", keywords: "preferences",
                          run: { [weak self] in self?.openSettings() }),
        ]
    }
    @objc private func find() {
        if window?.isKeyWindow != true { showLibrary() }
        library.showTranscript = true
        library.focusFind = true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if library.synced != nil {
            switch item.action {
            case #selector(toggle), #selector(recordNow), #selector(showSettings), #selector(showLibrary): break
            default: return false
            }
        }
        switch item.action {
        case #selector(toggle):
            return !library.readOnly && !library.starting && (library.live != nil || NSApp.modalWindow == nil)
        case #selector(recordNow):
            return !library.readOnly && !library.starting && library.live == nil && NSApp.modalWindow == nil
        case #selector(find): return !library.showingActions && library.selected != nil
        case #selector(copyContent):
            return !library.showingActions && window?.isKeyWindow == true && (library.transcriptVisible
                ? !library.segments.isEmpty : library.document?.summary.isEmpty == false)
        case #selector(reveal): return !library.showingActions && library.selected != nil
        case #selector(showSummary), #selector(showTranscript):
            let transcript = item.action == #selector(showTranscript)
            item.state = library.selected != nil && !library.showingActions && library.transcriptVisible == transcript ? .on : .off
            return library.selected != nil && !library.isLive && window?.isKeyWindow == true
        case #selector(showActions):
            item.state = library.showingActions ? .on : .off
            return !library.actionItems.isEmpty
        case #selector(previous), #selector(nextMeeting): return window?.isKeyWindow == true
        case #selector(rename): return editable != nil
        case #selector(pin):
            item.title = past?.pinned == true ? "Unpin Meeting" : "Pin Meeting"
            return editable != nil
        case #selector(trash):
            // ⌘⌫ belongs to whatever text is being typed, in this window or any other (Settings, the start panel).
            let typing = NSApp.keyWindow?.firstResponder is NSText || window?.firstResponder is NSText
            return !typing && past.map { library.trashBlocker($0) == nil } ?? false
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
        let now = file.addItem(withTitle: "Start Recording Now", action: #selector(recordNow), keyEquivalent: "r")
        now.keyEquivalentModifierMask = [.command, .option]
        now.target = self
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
        edit.addItem(withTitle: "Go to Meeting or Command…", action: #selector(commandPalette), keyEquivalent: "k").target = self
        let searching = edit.addItem(withTitle: "Search Meetings", action: #selector(search), keyEquivalent: "f")
        searching.keyEquivalentModifierMask = [.command, .shift]
        searching.target = self
        edit.addItem(withTitle: "Find in Transcript", action: #selector(find), keyEquivalent: "f").target = self
        let view = section("View")
        let summary = view.addItem(withTitle: "Summary", action: #selector(showSummary), keyEquivalent: "1")
        summary.keyEquivalentModifierMask = [.command, .option]
        summary.target = self
        let transcript = view.addItem(withTitle: "Transcript", action: #selector(showTranscript), keyEquivalent: "2")
        transcript.keyEquivalentModifierMask = [.command, .option]
        transcript.target = self
        view.addItem(.separator())
        let actions = view.addItem(withTitle: "Action Items", action: #selector(showActions), keyEquivalent: "3")
        actions.keyEquivalentModifierMask = [.command, .option]
        actions.target = self
        let windows = section("Window")
        windows.addItem(withTitle: "Previous Meeting", action: #selector(previous), keyEquivalent: "[").target = self
        windows.addItem(withTitle: "Next Meeting", action: #selector(nextMeeting), keyEquivalent: "]").target = self
        windows.addItem(.separator())
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        // An empty Help menu still carries the system's search field, which finds every command above.
        let help = section("Help")
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
        NSApp.helpMenu = help
    }
}
