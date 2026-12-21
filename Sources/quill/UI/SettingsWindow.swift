import SwiftUI

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    let rootOverride: Bool
    var canSave: () -> Bool = { false }
    var onSave: () -> Void = {}
    var readMic: () -> String? = { InputDevices.selectedUID }
    var setMic: (String?) -> Void = { InputDevices.selectedUID = $0 }
    private(set) var window: NSWindow?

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
                if Config.folders?.stale == true || Config.folders?.failed == true {
                    editor.pane = .recording
                    editor.error = "Choose your folders again to renew access, then restart Quilla."
                }
                prepare(editor)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Can’t open Settings"
                alert.informativeText = ((error as? SettingsError) ?? .file).rawValue
                alert.runModal()
                return
            }
        }
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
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
        editor.close = { [weak window] in window?.close() }
        editor.save = { [weak self, weak editor] in
            guard let self, let editor else { return }
            do {
                let cleanupFailed = try editor.document.save(editor.draft, currentMic: readMic(),
                                                            idle: canSave(), setMic: setMic)
                onSave()
                editor.close()
                if cleanupFailed {
                    let alert = NSAlert()
                    alert.messageText = "Saved, but couldn’t remove a previous Keychain item"
                    alert.informativeText = "Quilla no longer uses that item. Review Quilla Mac entries in Keychain Access."
                    alert.runModal()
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

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
    }
}
