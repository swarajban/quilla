import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var connection: Connection?
    @State private var server = ""
    @State private var token = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://library.example.com", text: $server)
                        .keyboardType(.URL).textContentType(.URL)
                    SecureField("Device token", text: $token)
                } header: {
                    Text("Meeting library")
                } footer: {
                    Text("Use an HTTPS server you trust and its device token, not an OpenAI key. Both values stay in this iPhone’s Keychain. Enter a new token to change servers.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                if let error { Text(error).foregroundStyle(.red) }
                if connection != nil {
                    Section {
                        Button("Disconnect library", role: .destructive) {
                            do {
                                try Keychain.clear()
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
        if server == connection?.base.absoluteString && token.isEmpty { dismiss(); return }
        guard let next = Connection(server: server, token: token) else {
            error = "Enter an HTTPS base URL and a device token."
            return
        }
        do {
            try Keychain.save(next)
            connection = next
            dismiss()
        } catch { self.error = "Couldn’t save to Keychain." }
    }
}
