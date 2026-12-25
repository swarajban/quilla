import Carbon.HIToolbox

/// One system-wide hot key registered with the window server. It needs no
/// Accessibility or Input Monitoring permission and works in the sandbox,
/// because the system delivers only this one combination to the app.
@MainActor
final class GlobalHotKey {
    var pressed: () -> Void = {}
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Register `shortcut`, replacing any earlier one. False when the system
    /// refuses, which usually means another app already holds it.
    @discardableResult
    func use(_ shortcut: RecordShortcut) -> Bool {
        if let key {
            UnregisterEventHotKey(key)
            self.key = nil
        }
        guard let code = shortcut.keyCode else { return true }
        if handler == nil {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { owner.pressed() }
                return noErr
            }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return false }
        }
        // 'QULA'
        let id = EventHotKeyID(signature: 0x5155_4C41, id: 1)
        return RegisterEventHotKey(code, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &key) == noErr && key != nil
    }
}
