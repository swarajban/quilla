import SwiftUI
import UserNotifications

@MainActor
enum RecordingAlerts {
    static let preference = "alertOnRecordingInterruption"
    static let identifier = "recording-interrupted"

    static func post(_ alert: Recorder.Alert) {
        guard UserDefaults.standard.bool(forKey: preference),
              UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        switch alert {
        case .stopped:
            content.title = "Recording isn’t running"
            content.body = "Open Quilla to check the microphone and connection."
        case .audioLost:
            content.title = "Transcription is falling behind"
            content.body = "The 30-second buffer filled up. Some words may be missing. Check your connection."
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}

@MainActor
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var connection: Connection?
    @Binding var hasKey: Bool
    @State private var server = ""
    @State private var token = ""
    @State private var key = ""
    @State private var error: String?
    @AppStorage(RecordingAlerts.preference) private var interruptionAlerts = false
    @State private var requestingAlerts = false
    @State private var alertsDenied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(hasKey ? "Replacement xAI API key" : "xAI API key", text: $key)
                        .privacySensitive()
                    if hasKey {
                        Button("Remove xAI key", role: .destructive) {
                            do {
                                try Keychain.xai.clear()
                                hasKey = false
                                dismiss()
                            } catch { self.error = "Couldn’t clear Keychain." }
                        }
                    }
                } header: {
                    Text("Live transcription")
                } footer: {
                    Text("Use your own xAI API key. It stays in this iPhone’s Keychain and is sent only to xAI. Streaming may incur charges.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Section {
                    TextField("https://library.example.com", text: $server)
                        .keyboardType(.URL).textContentType(.URL)
                    SecureField("Device token", text: $token)
                        .privacySensitive()
                } header: {
                    Text("Meeting library (optional)")
                } footer: {
                    Text("Use a trusted HTTPS server and its device token, never an API key. Saving text and requesting summaries are optional. Browsing needs a read-enabled token. Enter a new token to change servers.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                if let error { Text(error).foregroundStyle(.red) }
                if connection != nil {
                    Section {
                        Button("Disconnect library", role: .destructive) {
                            do {
                                try Keychain.library.clear()
                                connection = nil
                                dismiss()
                            } catch { self.error = "Couldn’t clear Keychain." }
                        }
                    } footer: {
                        Text("Disconnecting doesn’t delete local drafts or saved meetings.")
                    }
                }
                Section {
                    Toggle("Recording interruption alerts", isOn: Binding(
                        get: { interruptionAlerts },
                        set: changeAlerts
                    )).disabled(requestingAlerts)
                    if alertsDenied {
                        Button("Allow notifications in iPhone Settings") {
                            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                        }
                    }
                } footer: {
                    Text("Show a private local alert if the microphone stops or the 30-second buffer overflows while Quilla is in the background. Recording never restarts automatically.")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
            }
            .onAppear { server = connection?.base.absoluteString ?? "" }
        }
    }

    private func changeAlerts(_ enable: Bool) {
        let center = UNUserNotificationCenter.current()
        if !enable {
            interruptionAlerts = false
            alertsDenied = false
            center.removeDeliveredNotifications(withIdentifiers: [RecordingAlerts.identifier])
            return
        }
        requestingAlerts = true
        Task {
            defer { requestingAlerts = false }
            do {
                interruptionAlerts = try await center.requestAuthorization(options: [.alert])
                alertsDenied = !interruptionAlerts
            } catch { self.error = "Couldn’t enable notifications. Check iPhone Settings." }
        }
    }

    private func save() {
        do {
            let changeLibrary = server != (connection?.base.absoluteString ?? "") || !token.isEmpty
            let next = Connection(server: server, token: token)
            if changeLibrary && next == nil {
                error = "Enter an HTTPS base URL and a device token."
                return
            }
            let newKey = XAIKey(key, deviceToken: connection?.token)
            if !key.isEmpty && newKey == nil {
                error = "Enter your xAI API key, not a device token."
                return
            }
            if let next {
                let existing = try Keychain.transcriptionKey()
                guard next.token != newKey?.value, next.token != existing?.value else {
                    error = "Use a separate device token for the library."
                    return
                }
                try Keychain.save(next)
                connection = next
            }
            if let newKey {
                try Keychain.save(newKey)
                hasKey = true
            }
            token = ""
            key = ""
            dismiss()
        } catch { self.error = "Couldn’t save to Keychain." }
    }
}
