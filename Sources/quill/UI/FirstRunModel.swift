import ServiceManagement
import SwiftUI

/// Opening Quilla at login. The sandboxed app registers itself with macOS; the
/// local build keeps the LaunchAgent that `quill install` manages.
struct LoginItem: Sendable {
    enum State: Equatable, Sendable { case off, on, needsApproval, unavailable }

    var state: @MainActor @Sendable () -> State
    var set: @MainActor @Sendable (Bool) throws -> Void

    static let app = LoginItem(
        state: {
            switch SMAppService.mainApp.status {
            case .enabled: return .on
            case .requiresApproval: return .needsApproval
            case .notRegistered: return .off
            case .notFound: return .unavailable
            @unknown default: return .unavailable
            }
        },
        set: { on in
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        })

    /// Whether the local build's LaunchAgent is installed.
    static var agentInstalled: Bool {
        FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.swarajban.quill.plist").path)
    }
}

/// Quit and open again, for the one change that needs it: a new recordings
/// folder. The new instance waits for this one to let go of the recorder lock.
enum Relaunch {
    private static let key = "firstRun.relaunchedAt"

    static var available: Bool { MacPermissions.bundled }

    /// Open a second instance, then quit this one. If macOS won't open it,
    /// this one stays and `failed` says so: Quilla must never just vanish.
    @MainActor static func now(whenIdle: @escaping @MainActor () -> Bool,
                               failed: @escaping @MainActor () -> Void = Relaunch.explain) {
        guard whenIdle() else { return failed() }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, error in
            let opened = app != nil && error == nil
            Task { @MainActor in
                guard opened, whenIdle() else {
                    UserDefaults.standard.removeObject(forKey: key)
                    failed()
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    @MainActor static func explain() {
        let alert = NSAlert()
        alert.messageText = "Restart Quilla later"
        alert.informativeText = "Your settings are saved. Wait until recording, processing and sync have finished, then quit and reopen Quilla."
        alert.runModal()
    }

    /// The recorder lock for this launch. Right after `now()` the previous
    /// instance may still be exiting, so give it a few seconds.
    static func lock() throws -> RecorderLock? {
        var lock = try RecorderLock()
        let requested = UserDefaults.standard.double(forKey: key)
        guard lock == nil, abs(Date().timeIntervalSince1970 - requested) < 15 else { return lock }
        UserDefaults.standard.removeObject(forKey: key)
        for _ in 0..<60 where lock == nil {
            usleep(100_000)
            lock = try RecorderLock()
        }
        return lock
    }
}

@MainActor @Observable
final class FirstRunModel {
    typealias Step = FirstRunProgress.Step

    let progress: FirstRunProgress
    let sandboxed: Bool
    let steps: [Step]
    /// The real home folder: a sandboxed app's own home is its container.
    let home: String
    private(set) var step: Step
    var error: String? {
        didSet { if let error, error != oldValue { announce(error) } }
    }
    /// Speaks an error for VoiceOver, which would otherwise not notice the line appear.
    var announce: @MainActor (String) -> Void = MacPermissions.announce

    var open: () throws -> SettingsDocument = { throw SettingsError.file }
    var canSave: () -> Bool = { true }
    var chooseFolder: (_ message: String, _ start: URL?) -> URL? = { _, _ in nil }
    var chooseFile: (_ start: URL?) -> URL? = { _ in nil }
    var bookmark: (URL) throws -> String = FolderAccess.bookmark
    var microphoneState: () -> DiagnosticFacts.Permission = MacPermissions.microphone
    var requestMicrophone: @Sendable () async -> Void = MacPermissions.requestMicrophone
    var notificationState: @Sendable () async -> DiagnosticFacts.Permission = MacPermissions.notifications
    var requestNotifications: @Sendable () async -> Void = MacPermissions.requestNotifications
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var login: LoginItem?
    var close: () -> Void = {}
    var relaunch: (() -> Void)?

    // Folders
    private(set) var recordings = ""
    private(set) var notes = ""
    private(set) var found: Int?
    private var bookmarks: [String: String] = [:]
    private var startedWith: SettingsDocument?
    /// A folder the imported settings used, offered as where to start looking.
    private(set) var suggestedRecordings: String?
    private(set) var suggestedNotes: String?

    // Processing
    var choice: ProcessingChoice
    var typed: [Credential: String] = [:]
    private(set) var saved: Set<Credential> = []

    // Import
    private(set) var plan: ConfigImport?
    private var reviewedDocument: SettingsDocument?
    private(set) var imported = false

    // Permissions and login
    private(set) var microphone = DiagnosticFacts.Permission.unknown
    private(set) var notifications = DiagnosticFacts.Permission.unknown
    private(set) var loginState = LoginItem.State.unavailable

    init(progress: FirstRunProgress, sandboxed: Bool, login: LoginItem?, home: String) {
        self.progress = progress
        self.sandboxed = sandboxed
        self.login = login
        self.home = home
        let all = progress.steps(loginAvailable: login != nil)
        let resumed = progress.step
        steps = all
        step = all.contains(resumed) && resumed != .done ? resumed : .welcome
        choice = ProcessingChoice()
    }

    /// Read what is already saved, so setup shows the truth when it is reopened.
    func load() {
        guard let document = try? open() else { return }
        adopt(document)
        startedWith = document
    }

    private func adopt(_ document: SettingsDocument) {
        reviewedDocument = document
        recordings = document.initial.recordings
        notes = document.initial.notes
        bookmarks = [:]
        choice = ProcessingChoice(document.initial)
        saved = Set(Credential.allCases.filter { document.has($0) || $0.override(in: document.environment)?.isEmpty == false })
        typed = [:]
    }

    var index: Int { steps.firstIndex(of: step) ?? 0 }
    var needsRestart: Bool {
        guard let startedWith, let reviewedDocument else { return false }
        var draft = reviewedDocument.initial
        draft.recordings = recordings
        draft.notes = notes
        draft.bookmarks = bookmarks
        if sandboxed {
            let original = startedWith.file.json["mac_bookmarks"] as? [String: String]
            let saved = reviewedDocument.file.json["mac_bookmarks"] as? [String: String] ?? [:]
            for (key, value) in saved where value != original?[key] && draft.bookmarks[key] == nil {
                draft.bookmarks[key] = value
            }
        }
        return !startedWith.restartReasons(draft).isEmpty
    }

    func display(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded == home { return "~" }
        return expanded.hasPrefix(home + "/") ? "~" + expanded.dropFirst(home.count) : expanded
    }

    var primaryTitle: String {
        switch step {
        case .welcome: "Get Started"
        case .done: needsRestart && relaunch != nil ? "Restart Quilla" : "Start Using Quilla"
        default: "Continue"
        }
    }

    func verdict(_ key: Credential) -> KeyFormat.Verdict? {
        KeyFormat.check(typed[key] ?? "", for: key)
    }

    var canContinue: Bool {
        plan == nil && (step != .processing || !choice.keys.contains(where: { verdict($0)?.blocks == true }))
    }

    // MARK: Moving

    func back() {
        error = nil
        guard index > 0 else { return }
        show(steps[index - 1])
    }

    func advance() {
        guard canContinue else { return }
        error = nil
        do {
            switch step {
            case .folders: try saveFolders()
            case .processing: try saveProcessing()
            case .done:
                // Restarting stops a recording, and setup doesn't block the
                // rest of the app, so one may be running.
                if needsRestart, relaunch != nil, !canSave() { throw SettingsError.busy }
                let restart = needsRestart ? relaunch : nil
                finish()
                restart?()
                return
            default: break
            }
        } catch {
            self.error = ((error as? SettingsError) ?? .file).rawValue
            return
        }
        show(steps[min(index + 1, steps.count - 1)])
    }

    private func show(_ next: Step) {
        step = next
        progress.step = next
        if next == .permissions || next == .done { Task { await refreshPermissions() } }
        if next == .login { loginState = login?.state() ?? .unavailable }
    }

    /// Leave setup for good. Nothing typed but not yet saved is kept.
    func skip() {
        finish()
    }

    private func finish() {
        progress.finish()
        close()
    }

    // MARK: Saving

    private func save(_ edit: (inout SettingsValues) -> Void) throws {
        guard let document = reviewedDocument else { throw SettingsError.file }
        try document.file.check()
        var draft = document.initial
        edit(&draft)
        _ = try document.save(draft, currentMic: document.initial.mic, idle: canSave()) { _ in }
        adopt(try open())
    }

    private func saveFolders() throws {
        let chosen = (recordings: recordings, notes: notes, bookmarks: bookmarks)
        try save { draft in
            draft.recordings = chosen.recordings
            draft.notes = chosen.notes
            draft.bookmarks = chosen.bookmarks
        }
    }

    private func saveProcessing() throws {
        let choice = self.choice
        // Only the keys whose fields are showing: one typed and then hidden
        // by a change of mind is not saved.
        let typed = self.typed.filter { !$0.value.isEmpty && choice.keys.contains($0.key) }
        try save { draft in
            choice.apply(to: &draft)
            for (key, value) in typed { draft.credentials[key] = SecretEdit(value: value) }
        }
    }

    // MARK: Folders

    func pick(_ key: String) {
        let recording = key == "recordings_dir"
        let suggestion = recording ? suggestedRecordings : suggestedNotes
        let message = recording ? "Choose the folder Quilla records into." : "Choose the folder for copies of your summaries."
        guard let url = chooseFolder(message, suggestion.map { URL(fileURLWithPath: $0, isDirectory: true) }) else { return }
        defer { if sandboxed { url.stopAccessingSecurityScopedResource() } }
        error = nil
        if sandboxed {
            do {
                bookmarks[key] = try bookmark(url)
            } catch {
                self.error = SettingsError.bookmark.rawValue
                return
            }
        }
        if recording {
            recordings = url.path
            found = ExistingRecordings.count(in: url)
        } else {
            notes = url.path
        }
    }

    func reset(_ key: String) {
        bookmarks[key] = nil
        if key == "recordings_dir" {
            recordings = ""
            found = nil
        } else {
            notes = ""
        }
    }

    // MARK: Import

    func chooseImport() {
        error = nil
        let start = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".config/quill", isDirectory: true)
        guard let url = chooseFile(start) else { return }
        defer { if sandboxed { url.stopAccessingSecurityScopedResource() } }
        do {
            guard let data = try? Data(contentsOf: url) else { throw ConfigImport.Failure.unreadable }
            guard let document = reviewedDocument else { throw SettingsError.file }
            try document.file.check()
            plan = try ConfigImport(data: data, into: document.initial, sandboxed: sandboxed, home: home)
        } catch {
            plan = nil
            self.error = (error as? ConfigImport.Failure)?.message ?? ((error as? SettingsError) ?? .file).rawValue
        }
    }

    func cancelImport() {
        plan = nil
    }

    func applyImport() {
        guard let plan, let document = reviewedDocument else { return }
        error = nil
        do {
            try document.file.check()
            _ = try document.save(plan.values, currentMic: document.initial.mic, idle: canSave()) { _ in }
            adopt(try open())
            suggestedRecordings = plan.recordings
            suggestedNotes = plan.notes
            imported = plan.importsAnything
            self.plan = nil
            show(.folders)
        } catch {
            self.error = ((error as? SettingsError) ?? .file).rawValue
        }
    }

    // MARK: Permissions and login

    func refreshPermissions() async {
        microphone = microphoneState()
        notifications = await notificationState()
    }

    func allowMicrophone() async {
        await requestMicrophone()
        await refreshPermissions()
    }

    func allowNotifications() async {
        await requestNotifications()
        await refreshPermissions()
    }

    func openSettings(_ fix: Diagnostics.Fix) {
        if let url = MacPermissions.settings(fix) { openURL(url) }
    }

    func setLogin(_ on: Bool) {
        guard let login else { return }
        error = nil
        do {
            try login.set(on)
        } catch {
            self.error = "macOS didn’t accept the change. Check System Settings → General → Login Items."
        }
        loginState = login.state()
    }
}
