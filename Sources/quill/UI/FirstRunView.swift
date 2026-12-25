import SwiftUI
import UniformTypeIdentifiers

struct FirstRunView: View {
    @Bindable var model: FirstRunModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Plume().frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.plan == nil ? model.step.title : "Review settings").font(.system(size: 26, weight: .bold, design: .serif))
                        .accessibilityAddTraits(.isHeader)
                    Text("Step \(model.index + 1) of \(model.steps.count)").font(.callout).foregroundStyle(Color.muted)
                }
            }
            .padding(.horizontal, 30).padding(.top, 22).padding(.bottom, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch model.step {
                    case .welcome:
                        if let plan = model.plan { preview(plan) } else { welcome }
                    case .folders: folders
                    case .processing: processing
                    case .permissions: permissions
                    case .login: login
                    case .done: done
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 30).padding(.vertical, 10)
            }.id(model.step.rawValue + (model.plan == nil ? "" : "-import"))
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Color.rust).padding(.horizontal, 30).padding(.bottom, 10)
            }
            Divider()
            HStack(spacing: 12) {
                if model.step != .done {
                    Button("Skip Setup") { model.skip() }.pointingHand()
                        .help("Close setup. You can run it again from Settings → About.")
                }
                Spacer()
                if model.index > 0 {
                    Button("Back") { model.back() }.pointingHand()
                }
                if let plan = model.plan {
                    Button("Cancel Import") { model.cancelImport() }.pointingHand()
                    Button(!plan.importsAnything && plan.suggestsFolders ? "Use Folder Suggestions" : "Import These Settings") {
                        model.applyImport()
                    }.buttonStyle(.borderedProminent).tint(Color.clay).pointingHand()
                        .disabled(!plan.importsAnything && !plan.suggestsFolders)
                } else {
                    Button(model.primaryTitle) { model.advance() }.buttonStyle(.borderedProminent).pointingHand()
                        .tint(Color.clay).keyboardShortcut(.defaultAction).disabled(!model.canContinue)
                }
            }.controlSize(.large).padding(.horizontal, 24).padding(.vertical, 15)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.paper.ignoresSafeArea())
        .foregroundStyle(Color.type).tint(Color.rust)
        .toggleStyle(.switch).textFieldStyle(.roundedBorder)
    }

    private func point(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(Color.rust)
                .frame(width: 26).padding(.top, 1).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
                SettingsHint(detail)
            }
        }.accessibilityElement(children: .combine)
    }

    private func promise(_ text: String) -> some View {
        Label {
            SettingsHint(text)
        } icon: {
            Image(systemName: "lock.shield").foregroundStyle(Color.sage)
        }
    }

    // MARK: Welcome

    private var welcome: some View {
        Group {
            Text("Record meetings on this Mac and turn them into transcripts and notes. You can change any of these choices later in Settings.")
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            point("waveform", "Two tracks, one meeting",
                  "Quilla records your microphone separately from the call so it can tell your voice from the other speakers.")
            point("lock.shield", "You choose what leaves this Mac",
                  "Audio goes only to the transcription provider you pick, transcripts and meeting notes only to the summary provider you pick. Or keep everything here.")
            point("folder", "Plain files",
                  "Each meeting is a folder of audio, transcript and summary you can read without Quilla.")
            if model.sandboxed {
                SettingsCard("Already using Quill on this Mac?") {
                    SettingsHint("Review your old settings from ~/.config/quill/config.json. The file stays on this Mac and won’t be changed. Quit the old app before recording to avoid recording twice.")
                    if model.imported {
                        Label("Settings imported.", systemImage: "checkmark.circle").foregroundStyle(Color.sage)
                    } else {
                        Button("Choose Settings File…") { model.chooseImport() }.pointingHand()
                    }
                }
            }
        }
    }

    private func preview(_ plan: ConfigImport) -> some View {
        SettingsCard("From your other installation") {
            SettingsHint("Checked items will be imported. Your original settings file won’t change.")
            ForEach(plan.items) { item in
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: item.imported ? "checkmark.circle.fill" : "minus.circle")
                        .foregroundStyle(item.imported ? Color.sage : Color.muted)
                        .frame(width: 18).padding(.top, 2).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).fontWeight(.medium)
                        SettingsHint(item.detail)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(item.title), \(item.imported ? "will be imported" : "not imported"). \(item.detail)")
            }
        }
    }

    // MARK: Folders

    private var folders: some View {
        Group {
            SettingsCard("Recordings") {
                if model.recordings.isEmpty {
                    Text(model.sandboxed ? "Quilla’s own folder" : "~/Recordings").fontWeight(.medium)
                    SettingsHint(model.sandboxed
                        ? "Kept inside the app’s private storage. Choose a folder instead if you want to see your meetings in Finder or already have a recordings folder."
                        : "The standard folder. Choose another if your meetings live somewhere else.")
                    if let suggestion = model.suggestedRecordings {
                        SettingsHint("Your other install recorded into \(model.display(suggestion)). Choose that folder to keep one library.")
                    }
                } else {
                    Text(model.display(model.recordings)).fontWeight(.medium).textSelection(.enabled)
                    promise(ExistingRecordings.promise(model.found ?? 0))
                }
                HStack {
                    Button(model.recordings.isEmpty ? "Choose a Folder…" : "Choose Another…") { model.pick("recordings_dir") }
                        .pointingHand().accessibilityLabel("Choose recordings folder")
                    if !model.recordings.isEmpty {
                        Button("Use the Default") { model.reset("recordings_dir") }.pointingHand()
                    }
                }
            }
            SettingsCard("Copies of summaries (optional)") {
                if model.notes.isEmpty {
                    SettingsHint("For an Obsidian vault or any notes folder. Each new summary is also saved there as a Markdown file; recordings and transcripts stay in the recordings folder.")
                    if let suggestion = model.suggestedNotes {
                        SettingsHint("Your other install copied summaries into \(model.display(suggestion)).")
                    }
                } else {
                    Text(model.display(model.notes)).fontWeight(.medium).textSelection(.enabled)
                    SettingsHint("Each new summary is also saved here. Nothing already in this folder is changed.")
                }
                HStack {
                    Button(model.notes.isEmpty ? "Choose a Folder…" : "Choose Another…") { model.pick("notes_dir") }
                        .pointingHand().accessibilityLabel("Choose folder for summary copies")
                    if !model.notes.isEmpty {
                        Button("Turn Off") { model.reset("notes_dir") }.pointingHand()
                    }
                }
            }
        }
    }

    // MARK: Processing

    private func keyField(_ key: Credential, _ name: String) -> some View {
        let text = Binding(get: { model.typed[key] ?? "" }, set: { model.typed[key] = $0 })
        let saved = model.saved.contains(key)
        return VStack(alignment: .leading, spacing: 7) {
            if saved {
                Label("A key is already saved", systemImage: "checkmark.circle").font(.callout).foregroundStyle(Color.sage)
            }
            SecureField(saved ? "Replace \(name) API key" : "Paste your \(name) API key", text: text)
                .accessibilityLabel("\(name) API key")
            if let verdict = model.verdict(key) {
                Text(verdict.message).font(.callout).foregroundStyle(verdict.blocks ? Color.rust : Color.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !saved && text.wrappedValue.isEmpty {
                SettingsHint("You can add this key later in Settings → API Keys. \(name) can’t process meetings without it.")
            }
        }
    }

    private var processing: some View {
        Group {
            SettingsCard("Transcription") {
                Picker("Transcribe with", selection: $model.choice.transcription) {
                    Text("xAI · Cloud").tag(ProcessingChoice.Transcription.xai)
                    Text("Parakeet · On this Mac").tag(ProcessingChoice.Transcription.parakeet)
                    Text("Don’t transcribe").tag(ProcessingChoice.Transcription.off)
                }.pointingHand()
                if model.choice.transcription == .parakeet {
                    SettingsHint("English only. The first use downloads a model of about 600 MB.")
                }
                if model.choice.transcription == .xai { keyField(.xai, "xAI") }
            }
            SettingsCard("Summaries") {
                Picker("Summarize with", selection: $model.choice.summary) {
                    Text("xAI").tag(ProcessingChoice.Summary.xai)
                    Text("Anthropic").tag(ProcessingChoice.Summary.anthropic)
                    Text("No summaries").tag(ProcessingChoice.Summary.off)
                }.pointingHand().disabled(model.choice.transcription == .off)
                if model.choice.keys.contains(.anthropic) { keyField(.anthropic, "Anthropic") }
                if model.choice.transcription == .parakeet && model.choice.summary == .xai { keyField(.xai, "xAI") }
            }
            Label {
                Text(model.choice.disclosure).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: model.choice.keys.isEmpty ? "lock.shield" : "arrow.up.forward.circle")
                    .foregroundStyle(model.choice.keys.isEmpty ? Color.sage : Color.rust)
            }
            SettingsHint("Keys are saved in this Mac’s Keychain. Setup only checks their shape; nothing is sent until a recording needs it. Providers may charge for usage.")
        }
    }

    // MARK: Permissions

    private func permission(_ title: String, _ state: DiagnosticFacts.Permission, detail: String,
                            fix: Diagnostics.Fix, allow: (@MainActor () async -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: state == .allowed ? "checkmark.circle.fill" : state == .denied ? "exclamationmark.triangle.fill" : "circle")
                .foregroundStyle(state == .allowed ? Color.sage : state == .denied ? Color.rust : Color.muted)
                .frame(width: 18).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                SettingsHint(state == .allowed ? "Allowed." : state == .denied ? "Not allowed. Turn it on in System Settings." : detail)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if state == .notAsked, let allow {
                Button("Allow…") { Task { await allow() } }.pointingHand().accessibilityLabel("Allow \(title)")
            } else if state != .allowed {
                Button("Open System Settings") { model.openSettings(fix) }.pointingHand()
                    .accessibilityLabel("Open System Settings for \(title)")
            }
        }
    }

    private var permissions: some View {
        Group {
            SettingsCard("To record") {
                permission("Microphone", model.microphone, detail: "Your side of the meeting.",
                           fix: .privacy("Privacy_Microphone"), allow: { await model.allowMicrophone() })
                Divider()
                permission("System audio", .unknown,
                           detail: "Everyone else in the meeting. macOS asks when your first recording starts; choose Allow then.",
                           fix: .privacy("Privacy_ScreenCapture"), allow: nil)
            }
            if model.notifications != .unknown {
                SettingsCard("Optional") {
                    permission("Notifications", model.notifications,
                               detail: "Lets Quilla tell you when a recording stops by itself or fails.",
                               fix: .notifications, allow: { await model.allowNotifications() })
                }
            }
            SettingsHint("Change microphone and system audio access in System Settings → Privacy & Security. Manage alerts in Notifications.")
        }
        .task { await model.refreshPermissions() }
    }

    // MARK: Login

    private var login: some View {
        Group {
            SettingsCard("At login") {
                Toggle("Open Quilla when I log in", isOn: Binding(
                    get: { model.loginState == .on || model.loginState == .needsApproval },
                    set: { model.setLogin($0) })).pointingHand()
                SettingsHint("Quilla waits in the menu bar so recording is one click away when a meeting starts. It never records by itself.")
                if model.loginState == .needsApproval {
                    Label("macOS needs your approval in Login Items.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.rust)
                    Button("Open Login Items") {
                        if let url = MacPermissions.loginItems { model.openURL(url) }
                    }.pointingHand()
                }
            }
        }
    }

    // MARK: Done

    private func recap(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).frame(width: 100, alignment: .leading)
            Text(value).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }

    private var done: some View {
        Group {
            SettingsCard("Your setup") {
                recap("Recordings", model.recordings.isEmpty ? (model.sandboxed ? "Quilla’s own folder" : "~/Recordings")
                    : model.display(model.recordings))
                if !model.notes.isEmpty { recap("Summary copies", model.display(model.notes)) }
                recap("Transcription", model.choice.transcription == .off ? "Off"
                    : model.choice.transcription == .xai ? "xAI · Cloud" : "Parakeet · On this Mac")
                recap("Summaries", model.choice.transcription == .off || model.choice.summary == .off ? "Off"
                    : model.choice.summary == .anthropic ? "Anthropic" : "xAI")
                if let missing = model.choice.keys.first(where: { !model.saved.contains($0) }) {
                    Label("No \(missing == .anthropic ? "Anthropic" : "xAI") key yet. Add it in Settings → API Keys.",
                          systemImage: "exclamationmark.triangle").foregroundStyle(Color.rust)
                }
            }
            if model.needsRestart {
                Label(model.relaunch == nil ? "Quit and reopen Quilla to apply your changes."
                        : "Quilla will restart once to apply your changes.",
                      systemImage: "arrow.clockwise")
            }
            point("record.circle", "Record a meeting",
                  "Press ⌘R, or click the feather in the menu bar. Make sure everyone agrees to be recorded.")
            point("gearshape", "Change anything later",
                  "Settings (⌘,) has every option, a Diagnostics pane, and this setup under About.")
        }
    }
}

@MainActor
final class FirstRunWindow: NSObject, NSWindowDelegate {
    static let shared = FirstRunWindow()
    var canSave: () -> Bool = { true }
    private(set) var window: NSWindow?
    private(set) var model: FirstRunModel?

    private var pending = false
    private(set) var renewalWarning: String?

    /// Decide at launch whether setup should open by itself. The window is
    /// shown from `didLaunch`, after the library, so it ends up in front.
    static func openAtLaunch(hidden: Bool, canSave: @escaping () -> Bool) {
        shared.canSave = canSave
        if let folders = Config.folders, folders.stale,
           !SettingsFile.renewStaleBookmarks(at: Config.path, folders: folders) {
            shared.renewalWarning = "Folder access works for this launch, but Quilla couldn’t renew it. Choose the folder again in Settings → Recording, then restart."
        }
        shared.pending = FirstRunProgress(defaults: .standard)
            .opensAtLaunch(config: Config.current().state, hidden: hidden)
    }

    /// Called by the app delegate once launch has finished.
    static func didLaunch() {
        guard shared.pending, !MacPermissions.launchedAtLogin else { return }
        shared.pending = false
        shared.show()
    }

    func show(restart: Bool = false) {
        guard NSApp.modalWindow == nil else { return }
        if window == nil {
            let progress = FirstRunProgress(defaults: .standard)
            if restart { progress.restart() }
            let sandboxed = MacKeychain.sandboxed
            let model = FirstRunModel(progress: progress, sandboxed: sandboxed,
                                      login: sandboxed ? LoginItem.app : nil, home: MacPermissions.realHome)
            model.open = {
                try SettingsDocument(url: Config.path, mic: InputDevices.selectedUID,
                                     environment: ProcessInfo.processInfo.environment, vault: MacKeychain(),
                                     sandboxed: sandboxed)
            }
            model.canSave = { [weak self] in self?.canSave() ?? false }
            model.chooseFolder = { message, start in
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = true
                panel.message = message
                panel.prompt = "Choose"
                if let start { panel.directoryURL = start }
                return panel.runModal() == .OK ? panel.url : nil
            }
            model.chooseFile = { start in
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowedContentTypes = [.json]
                panel.showsHiddenFiles = true
                panel.message = "Choose the settings file from your other Quill install."
                panel.prompt = "Choose"
                if let start { panel.directoryURL = start }
                return panel.runModal() == .OK ? panel.url : nil
            }
            if Relaunch.available {
                model.relaunch = { [weak self] in
                    Relaunch.now(whenIdle: { self?.canSave() == true })
                }
            }
            model.load()
            prepare(model)
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func prepare(_ model: FirstRunModel) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Set Up Quilla"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        model.close = { [weak window] in window?.close() }
        let view = NSHostingView(rootView: FirstRunView(model: model))
        view.sizingOptions = []
        window.contentView = view
        window.center()
        self.model = model
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
        model = nil
    }
}

/// The open-at-login switch for the sandboxed app, shared by setup and Settings.
struct LoginItemToggle: View {
    let item: LoginItem
    @State private var state = LoginItem.State.unavailable
    @State private var failed = false

    var body: some View {
        Group {
            Toggle("Open Quilla when I log in", isOn: Binding(
                get: { state == .on || state == .needsApproval },
                set: { on in
                    do {
                        try item.set(on)
                        failed = false
                    } catch {
                        failed = true
                    }
                    state = item.state()
                })).pointingHand()
            SettingsHint("Quilla waits in the menu bar so recording is one click away. It never records by itself.")
            if state == .needsApproval || failed {
                Label(failed ? "macOS didn’t accept the change. Check Login Items in System Settings."
                        : "macOS needs your approval in Login Items.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.rust)
                Button("Open Login Items") {
                    if let url = MacPermissions.loginItems { NSWorkspace.shared.open(url) }
                }.pointingHand()
            }
        }
        .onAppear { state = item.state() }
    }
}
