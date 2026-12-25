import AppKit

/// Quick controls for the same recording session as the meetings window.
@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let stateLabel: NSMenuItem
    private let transcriptionLabel: NSMenuItem
    private let dictationLabel: NSMenuItem
    private let streamingLabel: NSMenuItem
    let toggleItem: NSMenuItem
    private let nowItem = NSMenuItem(title: "Start recording now", action: #selector(MenuBarController.startNowClicked), keyEquivalent: "r")
    private let liveItem: NSMenuItem
    private let dismissMeetingItem: NSMenuItem
    private let resumeItem: NSMenuItem
    private let micItem: NSMenuItem
    private let meetItem = NSMenuItem(title: "Name Meet speakers", action: nil, keyEquivalent: "")
    var meetRoot: URL?
    var onEditMeet: ((URL?) -> Void)?

    private var status = RecorderStatus()
    private var meetingHint = false
    private static let elapsedKey = "menuBarHidesElapsedTime"
    private let elapsedItem = NSMenuItem(title: "Show Time While Recording", action: #selector(MenuBarController.elapsedClicked),
                                         keyEquivalent: "")
    private let keepItem = NSMenuItem(title: "Keep Recording", action: #selector(MenuBarController.keepClicked), keyEquivalent: "")
    /// Overrules the silence countdown for the recording in progress.
    var onKeepRecording: (() -> Void)?
    private let shortcutItem = NSMenuItem(title: "Global Shortcut", action: nil, keyEquivalent: "")
    /// The chosen shortcut and whether the system accepted it.
    var shortcut: () -> (choice: RecordShortcut, registered: Bool) = { (.off, true) }
    var onShortcut: ((RecordShortcut) -> Void)?
    private let askAgainItem = NSMenuItem(title: "Ask Again About", action: nil, keyEquivalent: "")
    private let promptItem = NSMenuItem(title: "Show Meeting Prompt", action: #selector(MenuBarController.togglePrompt), keyEquivalent: "")
    var promptEnabled: (() -> Bool)?
    var onTogglePrompt: (() -> Void)?
    /// Apps the user asked never to be prompted about, and how to undo that.
    var ignoredApps: () -> [String] = { [] }
    var onAskAgain: ((String) -> Void)?
    private let pillItem = NSMenuItem(title: "Show Recording Pill", action: #selector(MenuBarController.pillClicked), keyEquivalent: "")
    /// The optional always-on-top recording indicator.
    var pillEnabled: () -> Bool = { false }
    var onTogglePill: (() -> Void)?
    private let levelsItem = NSMenuItem()
    private let levels = LevelsView(frame: NSRect(x: 0, y: 0, width: 260, height: 50))

    // Attention blinks alternate the feather with a variant frame (same
    // image size, so the status item's width never changes and neighbours
    // don't shift). A text badge would resize the item; a tint blink would
    // be stripped by menu-bar managers like Bartender.
    //   .idle    — dimmed feather pulse: meeting gone quiet, auto-stop soon
    //   .meeting — red record dot: another app has the mic, start recording
    enum BlinkStyle { case idle, meeting }
    private var blinking = false
    private var blinkStyle: BlinkStyle = .idle
    private var blinkOn = false
    private var blinkTimer: Timer?
    private var featherNormal: NSImage?
    private var featherDimmed: NSImage?
    private var recordDot: NSImage?

    var onToggle: (() -> Void)?
    /// Starts without the confirmation panel.
    var onStartNow: (() -> Void)?
    /// Items other features contribute, rebuilt each time the menu opens and
    /// shown as their own group above Settings.
    var extraItems: () -> [NSMenuItem] = { [] }
    private var extras = [NSMenuItem]()
    private let extrasEnd = NSMenuItem.separator()
    var onShow: (() -> Void)?
    var onSettings: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    var onQuit: (() -> Void)?
    var onResume: (() -> Void)?
    /// Toggles the live transcript panel; only meaningful while a streaming
    /// recording is active (the item is hidden otherwise).
    var onToggleLive: (() -> Void)?
    /// "Not a meeting — stop asking" while the detector's blink is live.
    var onDismissMeeting: (() -> Void)?
    /// Label for the resume item (nil hides it) — re-evaluated on menu open.
    var resumeLabel: () -> String? = { nil }

    // Mic picker plumbing — supplied by AppController.
    var micDevices: () -> [(uid: String, name: String)] = { [] }
    var selectedMicUID: () -> String? = { nil }
    var onSelectMic: ((String?) -> Void)?

    override init() {
        // NSObject init phasing: initialize all stored properties first, then
        // super.init(), and only then wire anything that references self.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        stateLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        transcriptionLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        dictationLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        toggleItem = NSMenuItem(
            title: "Start recording",
            action: #selector(toggleClicked),
            keyEquivalent: "r"
        )
        resumeItem = NSMenuItem(
            title: "Resume last meeting",
            action: #selector(resumeClicked),
            keyEquivalent: ""
        )
        streamingLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        liveItem = NSMenuItem(
            title: "Live Transcript",
            action: #selector(liveClicked),
            keyEquivalent: "l"
        )
        dismissMeetingItem = NSMenuItem(
            title: "Not a meeting — stop asking",
            action: #selector(dismissMeetingClicked),
            keyEquivalent: ""
        )
        micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        super.init()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        stateLabel.isEnabled = false
        menu.addItem(stateLabel)

        transcriptionLabel.isEnabled = false
        transcriptionLabel.isHidden = true
        menu.addItem(transcriptionLabel)

        dictationLabel.isEnabled = false
        dictationLabel.isHidden = true
        menu.addItem(dictationLabel)

        streamingLabel.isEnabled = false
        streamingLabel.isHidden = true
        menu.addItem(streamingLabel)

        levels.autoresizingMask = [.width]
        levelsItem.view = levels
        levelsItem.isHidden = true
        menu.addItem(levelsItem)

        menu.addItem(.separator())

        menu.addItem(withTitle: "Show Quilla", action: #selector(showClicked), keyEquivalent: "1").target = self
        menu.addItem(toggleItem)
        keepItem.isHidden = true
        keepItem.target = self
        menu.addItem(keepItem)
        nowItem.keyEquivalentModifierMask = [.command, .option]
        nowItem.toolTip = "Skip the confirmation and use the microphone chosen last time"
        menu.addItem(nowItem)

        resumeItem.isHidden = true
        menu.addItem(resumeItem)

        liveItem.isHidden = true
        menu.addItem(liveItem)

        meetItem.submenu = NSMenu()
        meetItem.submenu?.delegate = self
        menu.addItem(meetItem)

        dismissMeetingItem.isHidden = true
        menu.addItem(dismissMeetingItem)
        promptItem.target = self
        promptItem.isHidden = true
        promptItem.toolTip = "Offer to record in a floating panel when a meeting is detected"
        menu.addItem(promptItem)
        askAgainItem.submenu = NSMenu()
        askAgainItem.isHidden = true
        askAgainItem.toolTip = "Apps you chose not to be asked about when they use the microphone"
        menu.addItem(askAgainItem)

        let openFolder = NSMenuItem(
            title: "Open recordings folder",
            action: #selector(openFolderClicked),
            keyEquivalent: "o"
        )
        menu.addItem(openFolder)

        // Input picker; contents rebuild on every open so hotplugged mics
        // appear without a restart.
        micItem.submenu = NSMenu()
        menu.addItem(micItem)
        menu.addItem(elapsedItem)
        pillItem.target = self
        pillItem.toolTip = "A small always-on-top indicator with elapsed time, levels and Stop while recording"
        menu.addItem(pillItem)
        shortcutItem.submenu = NSMenu()
        menu.addItem(shortcutItem)

        menu.addItem(.separator())
        extrasEnd.isHidden = true
        menu.addItem(extrasEnd)

        menu.addItem(withTitle: "Settings…", action: #selector(settingsClicked), keyEquivalent: ",").target = self
        let quit = NSMenuItem(
            title: "Quit Quilla",
            action: #selector(quitClicked),
            keyEquivalent: "q"
        )
        menu.addItem(quit)

        for item in [toggleItem, nowItem, resumeItem, liveItem, dismissMeetingItem, openFolder, elapsedItem, quit] {
            item.target = self
        }

        statusItem.menu = menu

        if let button = statusItem.button {
            featherNormal = Self.featherImage()
            featherNormal?.isTemplate = true
            featherDimmed = featherNormal.map { Self.dimmed($0, alpha: 0.25) }
            recordDot = Self.recordDotImage()
            button.image = featherNormal
            button.imagePosition = .imageLeft
            // Digits of equal width keep the elapsed time from jittering.
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        show(status)
    }

    /// Same icon at a fraction of its alpha — the blink's "off" frame.
    /// Template rendering uses the alpha channel as the mask, so a 0.25
    /// alpha draw reads as a faint feather in the menu bar.
    private static func dimmed(_ image: NSImage, alpha: CGFloat) -> NSImage {
        let copy = NSImage(size: image.size)
        copy.lockFocus()
        image.draw(
            at: .zero,
            from: NSRect(origin: .zero, size: image.size),
            operation: .sourceOver,
            fraction: alpha
        )
        copy.unlockFocus()
        copy.isTemplate = true
        return copy
    }

    /// Solid red record dot, same 16pt canvas as the feather — the meeting
    /// detector's blink frame. Non-template so it stays red in any menu bar.
    private static func recordDotImage() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: NSRect(x: 3, y: 3, width: 10, height: 10)).fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    /// Show one recorder state everywhere at once: the icon and its text, the
    /// menu's status lines, and which actions are offered.
    func show(_ status: RecorderStatus) {
        self.status = status
        self.status.showsElapsed = !UserDefaults.standard.bool(forKey: Self.elapsedKey)
        stateLabel.title = status.headline
        streamingLabel.title = status.streamLine ?? ""
        streamingLabel.isHidden = status.streamLine == nil
        transcriptionLabel.title = status.pipelineLine ?? ""
        transcriptionLabel.isHidden = status.pipelineLine == nil
        levelsItem.isHidden = !status.isRecording
        keepItem.isHidden = status.stopsIn == nil || !status.isRecording
        toggleItem.title = meetingHint && status.phase == .idle ? "Start recording — meeting detected?" : status.toggleTitle
        toggleItem.isEnabled = status.canToggle
        nowItem.isHidden = status.phase != .idle
        meetItem.isHidden = status.phase != .idle
        micItem.isHidden = status.phase == .unavailable
        pillItem.isHidden = status.phase == .unavailable
        shortcutItem.isHidden = status.phase == .unavailable
        elapsedItem.state = self.status.showsElapsed ? .on : .off
        updateChrome()
    }

    /// Meter values, 0…1, for the two tracks of the recording in progress.
    func showLevels(microphone: Float, system: Float) {
        levels.show(microphone: microphone, system: system)
    }

    private func updateChrome() {
        guard let button = statusItem.button else { return }
        // Tint and text together: menu-bar managers (Bartender et al.) re-host
        // status items and may drop the tint, but the text always survives.
        button.contentTintColor = status.isRecording ? .systemRed : nil
        button.title = status.barTitle
        button.setAccessibilityLabel(status.spoken)
        button.toolTip = status.pipelineLine.map { "\(status.headline)\n\($0)" } ?? status.headline
        // Attention blinks swap the icon for one of the same size, so the
        // item's width (and the rest of the menu bar) stays still.
        if blinking {
            let off = blinkStyle == .idle ? featherDimmed : recordDot
            button.image = blinkOn ? featherNormal : off
        } else {
            button.image = featherNormal
        }
    }

    /// Mark the start-recording item while the detector thinks a meeting is
    /// live; cleared on any start or when the mic releases.
    func setMeetingHint(_ on: Bool) {
        meetingHint = on
        show(status)
    }

    /// The live-transcript toggle: visible only while a streaming session can
    /// feed the panel; checked while the panel is open.
    func updateLiveItem(visible: Bool, checked: Bool) {
        liveItem.isHidden = !visible
        liveItem.state = checked ? .on : .off
    }

    /// The detector-dismiss item, visible only while the meeting blink is on.
    func updateMeetingDismiss(visible: Bool) {
        dismissMeetingItem.isHidden = !visible
    }

    /// Blink the status item: idle-silence pulse or meeting-detected record
    /// dot, per style.
    func setBlinking(_ on: Bool, style: BlinkStyle = .idle) {
        if on && blinking && style != blinkStyle {
            blinkStyle = style
            updateChrome()
            return
        }
        guard on != blinking else { return }
        blinking = on
        blinkStyle = style
        blinkTimer?.invalidate()
        blinkTimer = nil
        if on, NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Reduce Motion: show the attention frame steadily instead of blinking.
            blinkOn = false
        } else if on {
            blinkOn = true
            blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.blinkOn.toggle()
                    self.updateChrome()
                }
            }
        }
        updateChrome()
    }

    /// Show dictation state (hotkey hint / dictating / transcribing) as a
    /// status line; nil hides it.
    func updateDictation(_ text: String?) {
        dictationLabel.title = text ?? ""
        dictationLabel.isHidden = text == nil
    }

    // Inlined Lucide feather SVG. Keeping it in source means the executable
    // has no separate resource bundle to install alongside it — true
    // single-binary.
    private static let featherSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" \
    viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" \
    stroke-linecap="round" stroke-linejoin="round">\
    <path d="M12.67 19a2 2 0 0 0 1.416-.588l6.154-6.172a6 6 0 0 0-8.49-8.49L5.586 9.914A2 2 0 0 0 5 11.328V18a1 1 0 0 0 1 1z"/>\
    <path d="M16 8 2 22"/>\
    <path d="M17.5 15H9"/>\
    </svg>
    """

    private static func featherImage() -> NSImage? {
        guard let data = featherSVG.data(using: .utf8),
              let image = NSImage(data: data)
        else { return nil }
        // Menu-bar status icons are nominally 18pt tall; size the SVG to match.
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    @objc private func toggleClicked() { onToggle?() }
    @objc private func startNowClicked() { onStartNow?() }
    @objc private func keepClicked() { onKeepRecording?() }
    @objc private func askAgainClicked(_ sender: NSMenuItem) { onAskAgain?(sender.title) }

    @objc private func togglePrompt() {
        onTogglePrompt?()
        promptItem.state = promptEnabled?() == true ? .on : .off
    }

    private func rebuildAskAgainMenu() {
        let apps = ignoredApps()
        askAgainItem.isHidden = apps.isEmpty
        askAgainItem.submenu?.removeAllItems()
        for app in apps {
            let item = NSMenuItem(title: app, action: #selector(askAgainClicked(_:)), keyEquivalent: "")
            item.target = self
            askAgainItem.submenu?.addItem(item)
        }
    }
    @objc private func shortcutClicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let choice = RecordShortcut(rawValue: raw) else { return }
        onShortcut?(choice)
    }

    /// Off plus the fixed combinations, checked on the current choice, with a
    /// line saying so when the system would not give us the one chosen.
    private func rebuildShortcutMenu() {
        guard let submenu = shortcutItem.submenu else { return }
        submenu.removeAllItems()
        submenu.autoenablesItems = false
        let current = shortcut()
        let hint = NSMenuItem(title: "Start or stop recording from any app", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        submenu.addItem(hint)
        for choice in RecordShortcut.allCases {
            let item = NSMenuItem(title: choice.label, action: #selector(shortcutClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = choice == current.choice ? .on : .off
            submenu.addItem(item)
        }
        if !current.registered {
            let taken = NSMenuItem(title: "\(current.choice.label) is in use by another app", action: nil, keyEquivalent: "")
            taken.isEnabled = false
            submenu.addItem(taken)
        }
        shortcutItem.title = current.choice == .off ? "Global Shortcut" : "Global Shortcut (\(current.choice.label))"
    }

    @objc private func pillClicked() {
        onTogglePill?()
        pillItem.state = pillEnabled() ? .on : .off
    }

    @objc private func elapsedClicked() {
        UserDefaults.standard.set(status.showsElapsed, forKey: Self.elapsedKey)
        show(status)
    }
    @objc private func showClicked() { onShow?() }
    @objc private func settingsClicked() { onSettings?() }
    @objc private func resumeClicked() { onResume?() }
    @objc private func liveClicked() { onToggleLive?() }
    @objc private func editMeet(_ sender: NSMenuItem) { onEditMeet?(sender.representedObject as? URL) }

    private func rebuildMeetMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        if let meetRoot, let dirs = try? FileManager.default.contentsOfDirectory(
            at: meetRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            for dir in dirs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).prefix(30) {
                guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path),
                      (try? SessionMeta.read(from: dir))?.meet == true else { continue }
                let item = menu.addItem(withTitle: dir.lastPathComponent, action: #selector(editMeet(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = dir
                if menu.items.count == 8 { break }
            }
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(withTitle: "Choose recording folder…", action: #selector(editMeet(_:)), keyEquivalent: "").target = self
    }
    @objc private func dismissMeetingClicked() { onDismissMeeting?() }
    @objc private func openFolderClicked() { onOpenFolder?() }
    @objc private func quitClicked() { onQuit?() }

    @objc private func micClicked(_ sender: NSMenuItem) {
        onSelectMic?(sender.representedObject as? String)
    }

    /// Rebuild the mic submenu each time the menu opens: "System default"
    /// plus every current input device, checked on the selection.
    private func rebuildMicMenu() {
        guard let submenu = micItem.submenu else { return }
        submenu.removeAllItems()
        let selected = selectedMicUID()
        let items: [(String, String?)] = [("System default", nil)]
            + micDevices().map { ($0.name, Optional($0.uid)) }
        for (title, uid) in items {
            let item = NSMenuItem(
                title: title, action: #selector(micClicked(_:)), keyEquivalent: ""
            )
            item.target = self
            item.representedObject = uid
            item.state = uid == selected ? .on : .off
            submenu.addItem(item)
        }
    }
}

extension MenuBarController: NSMenuDelegate {
    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        let identifier = ObjectIdentifier(menu)
        MainActor.assumeIsolated {
            if let submenu = meetItem.submenu, identifier == ObjectIdentifier(submenu) {
                rebuildMeetMenu(submenu)
                return
            }
            rebuildMicMenu()
            rebuildShortcutMenu()
            pillItem.state = pillEnabled() ? .on : .off
            rebuildAskAgainMenu()
            promptItem.isHidden = promptEnabled == nil
            promptItem.state = promptEnabled?() == true ? .on : .off
            if let menu = statusItem.menu {
                for item in extras { menu.removeItem(item) }
                extras = extraItems()
                for item in extras { menu.insertItem(item, at: menu.index(of: extrasEnd)) }
                extrasEnd.isHidden = extras.isEmpty
            }
            // The resume label embeds "(Nm ago)" — refresh it on every open.
            let label = resumeLabel()
            resumeItem.title = label ?? "Resume last meeting"
            resumeItem.isHidden = label == nil
        }
    }
}
