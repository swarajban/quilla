import AppIntents
import Foundation

struct RecordMeetingIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Meeting"
    static let description = IntentDescription("Open Quilla to confirm before recording an in-person meeting.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        RecordingRequest.shared.request()
        return .result()
    }
}

struct QuillaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RecordMeetingIntent(),
            phrases: ["Record a meeting with \(.applicationName)", "Start a meeting in \(.applicationName)"],
            shortTitle: "Record Meeting",
            systemImageName: "mic.fill"
        )
    }
}
