import AppKit
import AVFoundation
import UserNotifications

/// Live permission states and the explicit requests behind setup's buttons.
/// Reading a state never prompts.
enum MacPermissions {
    /// The notification center is only available to a bundled app.
    static var bundled: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    static func microphone() -> DiagnosticFacts.Permission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .allowed
        case .notDetermined: return .notAsked
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    static func requestMicrophone() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
    }

    static func notifications() async -> DiagnosticFacts.Permission {
        guard bundled else { return .unknown }
        return await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                let permission: DiagnosticFacts.Permission
                switch settings.authorizationStatus {
                case .authorized, .provisional: permission = .allowed
                case .denied: permission = .denied
                case .notDetermined: permission = .notAsked
                @unknown default: permission = .unknown
                }
                continuation.resume(returning: permission)
            }
        }
    }

    static func requestNotifications() async {
        guard bundled else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    static func settings(_ fix: Diagnostics.Fix) -> URL? {
        switch fix {
        case .privacy(let anchor): URL(string: "x-apple.systempreferences:com.apple.preference.security?" + anchor)
        case .notifications: URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        case .pane: nil
        }
    }

    /// Have VoiceOver read a message that appeared without a focus change.
    @MainActor static func announce(_ message: String) {
        guard let app = NSApp, let window = app.keyWindow ?? app.mainWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Whether macOS started Quilla as a login item, in which case it stays
    /// in the menu bar instead of opening a window.
    static var launchedAtLogin: Bool {
        func code(_ text: String) -> UInt32 { text.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == code("oapp") else { return false }
        return event.paramDescriptor(forKeyword: code("prdt"))?.enumCodeValue == code("lgit")
    }

    /// The user's real home folder. A sandboxed app's own home is its container.
    static var realHome: String {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return NSHomeDirectory() }
        return String(cString: directory)
    }

    static let loginItems = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
}
