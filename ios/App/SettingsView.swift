import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var connection: Connection?
    @Binding var hasKey: Bool
    @State private var server = ""
    @State private var token = ""
    @State private var key = ""
    @State private var error: String?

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
                    Text("Only for syncing text and requesting summaries. Use a trusted HTTPS server and its device token, never an API key. Enter a new token to change servers.")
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
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
            }
            .onAppear { server = connection?.base.absoluteString ?? "" }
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
