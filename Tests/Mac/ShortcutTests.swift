import Foundation
import Testing
@testable import quill

@Test func recordShortcutIsOffUntilChosenAndNeverAPlainKey() {
    #expect(RecordShortcut(rawValue: "anything else") == nil)
    #expect(RecordShortcut.off.keyCode == nil && RecordShortcut.off.modifiers == 0 && RecordShortcut.off.label == "Off")
    let control: UInt32 = 1 << 12, option: UInt32 = 1 << 11
    for shortcut in RecordShortcut.allCases where shortcut != .off {
        #expect(shortcut.keyCode != nil)
        #expect(shortcut.modifiers & control != 0 && shortcut.modifiers & option != 0)
        #expect(RecordShortcut(rawValue: shortcut.rawValue) == shortcut)
    }
    #expect(Set(RecordShortcut.allCases.map(\.label)).count == RecordShortcut.allCases.count)
    #expect(RecordShortcut.controlOptionR.keyCode == 15 && RecordShortcut.controlOptionSpace.keyCode == 49)
    #expect(RecordShortcut.controlOptionCommandR.modifiers == 256 + 2048 + 4096)
}
