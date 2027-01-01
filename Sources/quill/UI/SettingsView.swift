import SwiftUI

enum SettingsPane: String, CaseIterable {
    case keys = "API Keys", recording = "Recording", speech = "Transcription"
    case summary = "Summaries", sync = "Library Sync", advanced = "Advanced"
    case diagnostics = "Diagnostics", about = "About"

    var symbol: String {
        switch self {
        case .keys: "key"
        case .recording: "mic"
        case .speech: "waveform"
        case .summary: "doc.text"
        case .sync: "arrow.triangle.2.circlepath"
        case .advanced: "slider.horizontal.3"
        case .diagnostics: "stethoscope"
        case .about: "info.circle"
        }
    }
}

@MainActor @Observable
final class SettingsEditor {
    let document: SettingsDocument
    let inputs: [InputDevices.Device]
    let rootOverride: Bool
    let diagnostics = DiagnosticsModel()
    var draft: SettingsValues {
        didSet { if draft != oldValue { error = nil } }
    }
    var pane = SettingsPane.keys
    var error: String? {
        didSet { if let error, error != oldValue { MacPermissions.announce(error) } }
    }
    var close: () -> Void = {}
    var save: () -> Void = {}
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var setup: () -> Void = {}

    init(document: SettingsDocument, inputs: [InputDevices.Device], rootOverride: Bool) {
        self.document = document
        self.inputs = inputs
        self.rootOverride = rootOverride
        draft = document.initial
    }

    /// Follow a diagnostics row to where it can be fixed.
    func open(_ fix: Diagnostics.Fix) {
        let address: String
        switch fix {
        case .pane(let title):
            if let pane = SettingsPane(rawValue: title) { self.pane = pane }
            return
        case .privacy(let anchor):
            address = "x-apple.systempreferences:com.apple.preference.security?" + anchor
        case .notifications:
            address = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        }
        if let url = URL(string: address) { openURL(url) }
    }

    func choose(_ key: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        defer { if document.sandboxed { url.stopAccessingSecurityScopedResource() } }
        if document.sandboxed {
            do { draft.bookmarks[key] = try FolderAccess.bookmark(url) }
            catch { self.error = SettingsError.bookmark.rawValue; return }
        }
        if key == "recordings_dir" { draft.recordings = url.path }
        else { draft.notes = url.path }
    }
}

struct SettingsView: View {
    @Bindable var editor: SettingsEditor
    private var doc: SettingsDocument { editor.document }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Plume().frame(width: 28, height: 28)
                    Text("Settings").font(.system(size: 24, weight: .bold, design: .serif))
                }.padding(.leading, 7).padding(.bottom, 19)
                ForEach(SettingsPane.allCases, id: \.self) { pane in
                    let selected = pane == editor.pane
                    Button { editor.pane = pane } label: {
                        HStack(spacing: 9) {
                            Image(systemName: pane.symbol).frame(width: 20)
                            Text(pane.rawValue).fontWeight(selected ? .semibold : .regular)
                        }
                        .foregroundStyle(selected ? Color.rust : Color.type)
                        .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 35, alignment: .leading)
                        .background(Color.rust.opacity(selected ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).pointingHand().accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer()
                Label("Quilla for Mac", systemImage: "desktopcomputer")
                    .font(.callout).foregroundStyle(Color.muted).padding(.leading, 9)
            }
            .padding(.horizontal, 14).padding(.top, 24).padding(.bottom, 21)
            .frame(width: 194).background(Color.rail.ignoresSafeArea())
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 19) {
                        Text(editor.pane.rawValue).font(.system(size: 28, weight: .semibold, design: .serif))
                        switch editor.pane {
                        case .keys: keys
                        case .recording: recording
                        case .speech: speech
                        case .summary: summaries
                        case .sync: sync
                        case .advanced: advanced
                        case .diagnostics: DiagnosticsView(model: editor.diagnostics) { editor.open($0) }
                        case .about:
                            AboutView(sandboxed: doc.sandboxed, reveal: revealSettingsFile, setup: { editor.setup() })
                        }
                        ForEach(SettingsSections.sections(in: editor.pane)) { section in
                            group(section.title) { section.content() }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 30).padding(.vertical, 24)
                }.id(editor.pane)
                if let error = editor.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(Color.rust).padding(.horizontal, 24).padding(.bottom, 10)
                }
                Divider()
                HStack(spacing: 12) {
                    if editor.draft == doc.initial && (editor.pane == .diagnostics || editor.pane == .about) {
                        Spacer()
                        Button("Done", action: editor.close).pointingHand().keyboardShortcut(.cancelAction)
                    } else {
                        hint("Save between meetings.")
                        Spacer()
                        Button("Cancel", action: editor.close).pointingHand().keyboardShortcut(.cancelAction)
                        Button("Save Changes", action: editor.save).buttonStyle(.borderedProminent).pointingHand()
                            .tint(Color.clay).keyboardShortcut("s").disabled(editor.draft == doc.initial)
                    }
                }.controlSize(.large).padding(.horizontal, 24).padding(.vertical, 15)
            }
        }
        .background(Color.paper.ignoresSafeArea())
        .foregroundStyle(Color.type).tint(Color.rust)
        .toggleStyle(.switch).textFieldStyle(.roundedBorder)
    }

    private var revealSettingsFile: (@MainActor () -> Void)? {
        guard doc.file.original != nil else { return nil }
        let url = doc.file.url
        return { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private func hint(_ text: String) -> some View {
        SettingsHint(text)
    }

    @ViewBuilder private func problem(_ error: SettingsError?) -> some View {
        if let error {
            Text(error.rawValue).font(.callout).foregroundStyle(Color.rust).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggle(_ label: String, _ value: Binding<Bool>) -> some View {
        LabeledContent(label) {
            Toggle(label, isOn: value).labelsHidden().pointingHand()
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        SettingsCard(title, content: content)
    }

    private var keys: some View {
        Group {
            hint("Add only the providers you use. Reading local meetings and recording audio need no key.")
            group("xAI") {
                hint(doc.sandboxed ? "Cloud transcription and Grok summaries." : "Cloud transcription, dictation and Grok summaries.")
                credential(.xai, "xAI API key")
            }
            group("Anthropic") {
                hint("Claude summaries from your transcripts and meeting notes.")
                credential(.anthropic, "Anthropic API key")
            }
            Label {
                hint(doc.sandboxed ? "Keys are saved in this Mac’s Keychain, never in the settings file."
                    : "New keys go to this Mac’s Keychain. Replacing a config key removes its plaintext copy. Environment variables still take priority.")
            } icon: { Image(systemName: "lock.shield").foregroundStyle(Color.sage) }
        }
    }

    private func credential(_ key: Credential, _ label: String) -> some View {
        let edit = Binding(get: { editor.draft.credentials[key] ?? SecretEdit() }, set: {
            editor.draft.credentials[key] = $0.changed ? $0 : nil
        })
        return VStack(alignment: .leading, spacing: 7) {
            secret(edit, label, status: doc.status(key), saved: doc.has(key))
            if let verdict = KeyFormat.check(edit.wrappedValue.value, for: key) {
                Text(verdict.message).font(.callout).foregroundStyle(verdict.blocks ? Color.rust : Color.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The stop command is shown in full: it is something the user must be
    /// able to read before trusting, not a secret.
    private var hook: some View {
        let edit = $editor.draft.hook
        let clearing = edit.wrappedValue.clear
        return VStack(alignment: .leading, spacing: 9) {
            if let command = doc.hook {
                Text(command).font(.system(.callout, design: .monospaced)).strikethrough(clearing)
                    .foregroundStyle(clearing ? Color.muted : Color.type).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(clearing ? "Command to be cleared: \(command)" : "Current command: \(command)")
            } else {
                hint("No command.")
            }
            HStack {
                TextField(doc.hook == nil ? "Command to run" : "Replace with another command", text: edit.value)
                    .font(.system(.body, design: .monospaced)).accessibilityLabel("Stop command").disabled(clearing)
                if doc.hook != nil {
                    Button(clearing ? "Undo" : "Clear") {
                        edit.wrappedValue = SecretEdit(clear: !clearing)
                    }.pointingHand().accessibilityLabel(clearing ? "Undo clear command" : "Clear command")
                }
            }
            problem(SettingsDocument.problem(hook: edit.wrappedValue.value))
        }
    }

    private func secret(_ edit: Binding<SecretEdit>, _ label: String, status: String, saved: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(edit.wrappedValue.clear ? "Will clear on save" : status,
                  systemImage: edit.wrappedValue.clear ? "minus.circle" : saved ? "checkmark.circle" : "circle")
                .font(.callout).foregroundStyle(saved && !edit.wrappedValue.clear ? Color.sage : Color.muted)
            HStack {
                SecureField((saved ? "Replace " : "Enter ") + label, text: edit.value)
                    .accessibilityLabel(label).disabled(edit.wrappedValue.clear)
                if saved {
                    Button(edit.wrappedValue.clear ? "Undo" : "Clear") {
                        edit.wrappedValue = SecretEdit(clear: !edit.wrappedValue.clear)
                    }.pointingHand().accessibilityLabel((edit.wrappedValue.clear ? "Undo clear " : "Clear ") + label)
                }
            }
        }
    }

    private func folder(_ title: String, key: String, path: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            HStack {
                TextField(placeholder, text: path).accessibilityLabel(title).disabled(doc.sandboxed)
                Button("Choose…") { editor.choose(key) }.pointingHand().accessibilityLabel("Choose " + title)
                if !path.wrappedValue.isEmpty {
                    Button("Reset") { path.wrappedValue = ""; editor.draft.bookmarks[key] = nil }.pointingHand()
                }
            }
        }
    }

    private var recording: some View {
        Group {
            group("Audio input") {
                Picker("Microphone", selection: $editor.draft.mic) {
                    Text("System default").tag(String?.none)
                    if let uid = editor.draft.mic, !editor.inputs.contains(where: { $0.uid == uid }) {
                        Text("Unavailable microphone").tag(Optional(uid))
                    }
                    ForEach(editor.inputs, id: \.uid) { input in
                        Text(input.name).tag(Optional(input.uid))
                    }
                }.pointingHand()
                toggle("Reduce speaker echo", $editor.draft.voice)
                hint("Apple voice processing can lower playback volume. Leave it off for headphones.")
                Divider()
                toggle("Detect meetings", $editor.draft.detection)
                hint("When another app uses the microphone for 30 seconds, the menu bar icon blinks. Quilla never starts recording by itself. Restart to apply.")
            }
            group("Storage") {
                folder("Recordings", key: "recordings_dir", path: $editor.draft.recordings,
                       placeholder: doc.sandboxed ? "App recordings folder" : "~/Recordings")
                if editor.rootOverride { hint("The --out option overrides this folder for this launch.") }
                folder("Copy summaries to", key: "notes_dir", path: $editor.draft.notes, placeholder: "No additional copy")
                hint(doc.sandboxed ? "Choose grants access after restart. No files move." : "Restart to switch recording folders. Files stay in place.")
                hint("At launch Quilla can resume its own unfinished work. Choosing an existing folder doesn’t start transcription, summaries, sync or notes copies for its history.")
            }
        }
    }

    private var speech: some View {
        Group {
            group("Speech to text") {
                toggle("Transcribe meetings", $editor.draft.transcribe)
                hint("While off, new meetings stay audio-only even if you turn this back on.")
                Picker("Engine", selection: $editor.draft.engine) {
                    Text("xAI · Cloud").tag("xai")
                    Text("Parakeet · On device").tag("parakeet")
                    if !["xai", "parakeet"].contains(editor.draft.engine) {
                        Text("Unknown · Using Parakeet").tag(editor.draft.engine)
                    }
                }.pointingHand()
                if editor.draft.engine == "xai" {
                    hint("xAI receives audio for transcription. Usage may incur charges.")
                } else {
                    hint("English only. The first use downloads a model (about 600 MB). Turn off summaries and library sync for local processing.")
                }
                if !doc.sandboxed && editor.draft.dictate {
                    hint("Dictation uses this engine even when meeting transcription is off.")
                }
            }
            group("xAI options") {
                toggle("Stream live transcripts", $editor.draft.stream)
                hint("Without streaming, Quilla sends finished audio files instead.")
                LabeledContent("Language hint") {
                    TextField("en", text: $editor.draft.language).frame(width: 90).accessibilityLabel("Language hint")
                }
                problem(SettingsDocument.problem(language: editor.draft.language))
                Text("Key terms")
                TextEditor(text: $editor.draft.terms).frame(height: 72).accessibilityLabel("Key terms")
                    .border(Color.muted.opacity(0.22))
                if let error = SettingsDocument.problem(terms: editor.draft.terms) {
                    problem(error)
                } else {
                    hint("One name or phrase per line. Up to 100 terms, 50 characters each.")
                }
            }.disabled(editor.draft.engine != "xai")
        }
    }

    private var summaries: some View {
        Group {
            group("After transcription") {
                toggle("Generate a summary", $editor.draft.summarize)
                hint("Sends the transcript and any meeting notes to your provider. Usage may incur charges. Resume requires the original provider and summary setting.")
                Picker("Provider", selection: $editor.draft.provider) {
                    Text("xAI").tag("xai")
                    Text("Anthropic").tag("anthropic")
                    if !["xai", "anthropic"].contains(editor.draft.provider) {
                        Text("Unsupported provider").tag(editor.draft.provider)
                    }
                }.pointingHand().onChange(of: editor.draft.provider) {
                    editor.draft.model = editor.draft.provider == doc.initial.provider ? doc.initial.model : ""
                }
                LabeledContent("Model") {
                    TextField(editor.draft.provider == "anthropic" ? "claude-sonnet-5" : "grok-4.5",
                              text: $editor.draft.model).accessibilityLabel("Model")
                }
                if let error = SettingsDocument.problem(model: editor.draft.model) {
                    problem(error)
                } else {
                    hint("Leave blank for the provider default.")
                }
            }
            group("Custom instructions") {
                TextEditor(text: $editor.draft.prompt).frame(height: 120).accessibilityLabel("Summary prompt")
                    .border(Color.muted.opacity(0.22))
                hint("Leave blank for Quilla’s built-in prompt. Transcript safety rules always apply.")
            }
        }
    }

    private var sync: some View {
        Group {
            group("Remote library") {
                toggle("Sync new meetings", $editor.draft.sync)
                hint("Upload transcripts and summaries, never audio. No history import.")
                hint("After re-enabling sync, restart Quilla to retry pending uploads to their original destination. Saving doesn’t start uploads.")
                Divider()
                Text("Library URL")
                TextField("https://library.example.com", text: $editor.draft.endpoint)
                    .accessibilityLabel("Library URL")
                problem(SettingsDocument.problem(endpoint: editor.draft.endpoint))
                hint("Changing the destination requires removing or replacing its token first.")
            }
            group("Device token") {
                credential(.device_token, "device token")
                hint("Use a device token for this Mac, not an owner key. New tokens are saved in Keychain.")
                hint("To browse without uploading, leave Sync new meetings off. Choose Synced meetings in the sidebar with a read-enabled token. It grants access to the entire library.")
            }
        }
    }

    private var advanced: some View {
        Group {
            if doc.sandboxed {
                group("At login") {
                    LoginItemToggle(item: .app)
                }
                group("App Sandbox") {
                    hint("Global dictation and the stop command aren’t available in this build of Quilla.")
                }
            } else {
                group("Push-to-talk dictation") {
                    toggle("Enable dictation", $editor.draft.dictate)
                    Picker("Hold to talk", selection: $editor.draft.hotkey) {
                        Text("Right Option ⌥").tag("right_option")
                        if editor.draft.hotkey != "right_option" {
                            Text("Unsupported shortcut").tag(editor.draft.hotkey)
                        }
                    }.pointingHand()
                    hint("Release to paste. Requires Input Monitoring and Accessibility in System Settings. Restart Quilla after changing dictation.")
                }
                group("At login") {
                    hint(LoginItem.agentInstalled
                        ? "The login agent is installed: Quilla starts in the menu bar when you log in. To remove it, quit Quilla and run “quill install --uninstall” in Terminal."
                        : "To start Quilla in the menu bar at login, quit it and run “quill install --launch-at-login” in Terminal.")
                }
                group("After recording") {
                    hint("Run a trusted shell command after processing. Quilla appends the session folder as an argument. Stored in config, not Keychain. Never include secrets.")
                    hook
                }
            }
            group("Privacy & permissions") {
                HStack {
                    hint("Check access to your microphone and system audio.")
                    Spacer()
                    Button("Open Diagnostics") { editor.pane = .diagnostics }.pointingHand()
                }
            }
        }
    }
}
