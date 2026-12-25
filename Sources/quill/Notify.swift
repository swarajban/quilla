import Foundation
import UserNotifications

/// User-visible notifications. Inside the packaged .app, Quilla owns its
/// notifications via UNUserNotificationCenter, and a click opens the meeting
/// it is about (or the meetings window). A bare binary (dev build straight
/// from .build/) can't touch that API without an uncatchable ObjC crash, so
/// it falls back to osascript.
enum Notify {
    /// Opens the meetings window; set by the app controller.
    @MainActor static var onOpen: (() -> Void)?
    /// Opens one meeting folder in the meetings window; set by the app controller.
    @MainActor static var onOpenMeeting: ((URL) -> Void)?
    /// Categories other features register; add them before `configure()`.
    @MainActor static var categories = Set<UNNotificationCategory>()
    /// Handlers other features add, keyed by action identifier, or by
    /// `"open:<category>"` for a click on a notification of their category.
    /// They receive the notification's string values.
    @MainActor static var handlers = [String: ([String: String]) -> Void]()

    /// Add one button to notifications of a category, with what it does.
    @MainActor static func register(category: String, action: String, title: String,
                                    handler: @escaping ([String: String]) -> Void) {
        handlers[action] = handler
        guard bundled else { return }
        categories.insert(UNNotificationCategory(
            identifier: category,
            actions: [UNNotificationAction(identifier: action, title: title, options: [])],
            intentIdentifiers: [], options: []))
    }

    private static let delegate = NotificationDelegate()
    fileprivate static let meetingKey = "meeting"

    private static var bundled: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    /// Set the delegate and the registered categories. Shows nothing.
    @MainActor static func configure() {
        guard bundled else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.setNotificationCategories(categories)
    }

    /// Ask for notification permission. Called when a recording starts, when
    /// the user is there to answer, not at a hidden login launch; the system
    /// asks only the first time.
    static func askPermission() {
        guard bundled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { @Sendable _, _ in }
    }

    static func send(title: String, body: String, category: String? = nil, values: [String: String] = [:]) {
        guard bundled else {
            osascriptNotify(title: title, body: body)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = values
        if let category { content.categoryIdentifier = category }
        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                FileHandle.standardError.write(Data("notify failed: \(error)\n".utf8))
            }
        }
    }

    /// The pipeline finished a meeting; clicking the banner opens it.
    static func notesReady(_ dir: URL) {
        send(title: completionTitle(in: dir), body: title(of: dir), values: [meetingKey: dir.path])
    }

    static func completionTitle(in dir: URL) -> String {
        guard let raw = MeetingSidecar.object("meta.json", in: dir)?["recordingRevision"] as? String,
              let revision = UUID(uuidString: raw),
              let summary = Transcript.currentSummary(in: dir, revision: revision),
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Transcript ready" }
        return "Notes ready"
    }

    /// The meeting's displayed title (the user's rename first), read from its
    /// folder. A title that came from the calendar stays inside the app: a
    /// banner can show on the lock screen, so it falls back to the folder's
    /// own name or the time.
    static func title(of dir: URL) -> String {
        let started = (MeetingSidecar.object("meta.json", in: dir)?["started"] as? String)
            .flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        let resolved = MeetingTitle.resolve(in: dir, started: started)
        return resolved.source == .calendar
            ? MeetingTitle.fallback(folder: dir.lastPathComponent, started: started).text : resolved.text
    }

    /// Legacy path for unbundled dev runs: the notification is attributed to
    /// Script Editor (clicking it opens Script Editor — cosmetic).
    private static func osascriptNotify(title: String, body: String) {
        func quoted(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let script = "display notification \(quoted(body)) with title \(quoted(title))"
        let task = Process()
        task.launchPath = "/usr/bin/osascript"
        task.arguments = ["-e", script]
        try? task.run()
    }

    /// What a response to a notification should do, decided apart from the
    /// system objects so it can be checked without posting anything.
    enum Response: Equatable {
        case openLibrary
        case openMeeting(URL)
        case handler(String)
        case nothing
    }

    static func response(action: String, category: String, values: [String: String], handlers: Set<String>) -> Response {
        guard action == UNNotificationDefaultActionIdentifier else {
            return handlers.contains(action) ? .handler(action) : .nothing
        }
        if handlers.contains("open:\(category)") { return .handler("open:\(category)") }
        if let path = values[meetingKey], path.hasPrefix("/") {
            return .openMeeting(URL(fileURLWithPath: path, isDirectory: true))
        }
        return .openLibrary
    }
}

/// Show banners even while quill is "frontmost" (menu-bar apps often are),
/// and route notification clicks to the handlers above.
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let content = response.notification.request.content
        let category = content.categoryIdentifier
        var values = [String: String]()
        for (key, value) in content.userInfo {
            if let key = key as? String, let value = value as? String { values[key] = value }
        }
        await MainActor.run { [values] in
            switch Notify.response(action: action, category: category, values: values, handlers: Set(Notify.handlers.keys)) {
            case .openLibrary: Notify.onOpen?()
            case .openMeeting(let dir): Notify.onOpenMeeting?(dir)
            case .handler(let key): Notify.handlers[key]?(values)
            case .nothing: break
            }
        }
    }
}

/// Backwards-compatible free function — existing call sites unchanged.
func notifyUser(title: String, body: String) {
    Notify.send(title: title, body: body)
}
