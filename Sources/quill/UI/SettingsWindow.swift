import SwiftUI

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    let rootOverride: Bool
    /// The folder this launch records into, when it isn't the configured one.
    var recordingsRoot: URL?
    var canSave: () -> Bool = { false }
    var onSave: () -> Void = {}
    var readMic: () -> String? = { InputDevices.selectedUID }
    var setMic: (String?) -> Void = { InputDevices.selectedUID = $0 }
    private(set) var window: NSWindow?
    private var editor: SettingsEditor?
    /// Shown after a save that only takes effect at the next launch.
    var offerRestart: ([String]) -> Bool = { reasons in
        let alert = NSAlert()
        alert.messageText = "Saved. Restart Quilla to finish"
        alert.informativeText = SettingsDocument.restartNotice(reasons)
        if Relaunch.available { alert.addButton(withTitle: "Restart Now") }
        alert.addButton(withTitle: "Later")
        return alert.runModal() == .alertFirstButtonReturn && Relaunch.available
    }
    /// Asked before unsaved edits are thrown away; true means discard them.
    var confirmDiscard: () -> Bool = {
        let alert = NSAlert()
        alert.messageText = "Discard your changes?"
        alert.informativeText = "You changed settings that haven’t been saved."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    init(rootOverride: Bool) {
        self.rootOverride = rootOverride
    }

    func show() {
        guard NSApp.modalWindow == nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window == nil {
            do {
                let document = try SettingsDocument(url: Config.path, mic: readMic(),
                    environment: ProcessInfo.processInfo.environment, vault: MacKeychain(),
                    sandboxed: MacKeychain.sandboxed)
                let editor = SettingsEditor(document: document, inputs: InputDevices.inputs(), rootOverride: rootOverride)
                let root = recordingsRoot ?? Config.resolveRoot(cliOverride: nil)
                let overridden = rootOverride
                editor.diagnostics.gather = { await DiagnosticsProbe.facts(root: root, rootOverride: overridden) }
                editor.diagnostics.usage = { DiagnosticsProbe.usage(root: root) }
                if let guidance = Config.folders?.guidance ?? FirstRunWindow.shared.renewalWarning {
                    editor.pane = .recording
                    editor.error = guidance
                }
                prepare(editor)
            } catch {
                explain((error as? SettingsError) ?? .file)
                return
            }
        }
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Settings refuses a file it can't trust. Offer the two ways forward: look
    /// at the file, or keep it as a backup and begin with empty settings.
    private func explain(_ failure: SettingsError) {
        let alert = NSAlert()
        alert.messageText = "Can’t open Settings"
        // A healthy file Settings won't edit (a link) only gets the reason. A
        // file the recorder can't use either gets the way out.
        let problem = Config.problem()
        guard failure == .malformed || problem != nil else {
            alert.informativeText = failure.rawValue
            alert.runModal()
            return
        }
        alert.informativeText = """
            \(problem?.explanation ?? "Quilla’s settings file can’t be used.") Until it’s repaired, Quilla records \
            without transcribing, summarizing or syncing.

            Start Fresh keeps the file beside the new one as a backup and opens empty settings. Quilla then \
            goes back to its defaults, xAI transcription and summaries once a key is available, until you \
            choose otherwise. Keys saved in Keychain will need to be entered again.
            """
        alert.addButton(withTitle: "Show in Finder")
        alert.addButton(withTitle: "Start Fresh…")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([Config.path])
        case .alertSecondButtonReturn:
            do {
                guard canSave() else { throw SettingsError.busy }
                _ = try SettingsFile.setAside(Config.path)
                onSave()
                show()
            } catch {
                let failed = NSAlert()
                failed.messageText = "Couldn’t start fresh"
                failed.informativeText = ((error as? SettingsError) ?? .file).rawValue
                failed.runModal()
            }
        default:
            break
        }
    }

    func prepare(_ editor: SettingsEditor) {
        let size = NSSize(width: 790, height: 680)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Quilla Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        self.editor = editor
        editor.close = { [weak self] in
            guard let self, mayClose() else { return }
            self.window?.close()
        }
        editor.setup = { [weak self] in
            guard let self, mayClose() else { return }
            self.window?.close()
            FirstRunWindow.shared.show(restart: true)
        }
        editor.save = { [weak self, weak editor] in
            guard let self, let editor else { return }
            do {
                let restart = editor.document.restartReasons(editor.draft)
                let cleanupFailed = try editor.document.save(editor.draft, currentMic: readMic(),
                                                            idle: canSave(), setMic: setMic)
                onSave()
                self.window?.close()
                if cleanupFailed {
                    let alert = NSAlert()
                    alert.messageText = "Saved, but couldn’t remove a previous Keychain item"
                    alert.informativeText = "Quilla no longer uses that item. Review Quilla Mac entries in Keychain Access."
                    alert.runModal()
                }
                if !restart.isEmpty, offerRestart(restart) {
                    Relaunch.now(whenIdle: { [weak self] in self?.canSave() == true })
                }
            } catch {
                editor.error = ((error as? SettingsError) ?? .file).rawValue
            }
        }
        let view = NSHostingView(rootView: SettingsView(editor: editor))
        view.sizingOptions = []
        window.contentView = view
        window.contentMinSize = NSSize(width: 700, height: 470)
        window.center()
        self.window = window
    }

    /// Escape, Cancel, ⌘W and the close button all come through here.
    private func mayClose() -> Bool {
        guard let editor, editor.draft != editor.document.initial else { return true }
        return confirmDiscard()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        mayClose()
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
        editor = nil
    }
}
