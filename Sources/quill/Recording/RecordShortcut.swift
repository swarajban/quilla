import Foundation

/// The optional system-wide shortcut that starts or stops a recording from
/// any app. Off until the user picks one; the choices are fixed combinations
/// that no common app claims and that type nothing on their own.
enum RecordShortcut: String, CaseIterable, Sendable {
    case off
    case controlOptionR = "ctrl+opt+r"
    case controlOptionCommandR = "ctrl+opt+cmd+r"
    case controlOptionSpace = "ctrl+opt+space"

    private static let key = "recordShortcut"

    /// The user's choice; anything unknown reads as off.
    static var chosen: RecordShortcut {
        get { UserDefaults.standard.string(forKey: key).flatMap(RecordShortcut.init(rawValue:)) ?? .off }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    var label: String {
        switch self {
        case .off: "Off"
        case .controlOptionR: "⌃⌥R"
        case .controlOptionCommandR: "⌃⌥⌘R"
        case .controlOptionSpace: "⌃⌥Space"
        }
    }

    /// The virtual key code (ANSI R is 15, Space is 49); nil when off.
    var keyCode: UInt32? {
        switch self {
        case .off: nil
        case .controlOptionR, .controlOptionCommandR: 15
        case .controlOptionSpace: 49
        }
    }

    /// Carbon modifier bits: command 1 << 8, option 1 << 11, control 1 << 12.
    var modifiers: UInt32 {
        switch self {
        case .off: 0
        case .controlOptionR, .controlOptionSpace: 1 << 11 | 1 << 12
        case .controlOptionCommandR: 1 << 8 | 1 << 11 | 1 << 12
        }
    }
}
