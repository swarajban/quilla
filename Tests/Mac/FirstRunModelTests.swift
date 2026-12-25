import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import quill

private final class SetupVault: CredentialStore {
    let items = Mutex<[UUID: String]>([:])
    func read(_ id: UUID, for name: String) -> String? { items.withLock { $0[id] } }
    func add(_ value: String, id: UUID, for name: String) throws { items.withLock { $0[id] = value } }
    func remove(_ id: UUID, for name: String) throws { items.withLock { $0[id] = nil } }
}

@MainActor
final class SetupFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "quilla-setup-\(UUID().uuidString)"
    private let vault = SetupVault()
    var url: URL { root.appendingPathComponent("config.json") }
    var idle = true
    var closed = 0
    var relaunched = 0
    var folder: URL?
    var file: URL?
    var loginOn = false
    var announced: [String] = []
    var keychain: [String] { vault.items.withLock { Array($0.values) } }
    var config: ConfigSnapshot { ConfigSnapshot(state: ConfigState(contentsOf: url)) }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func model(sandboxed: Bool, login: Bool = false) -> FirstRunModel {
        let progress = FirstRunProgress(defaults: UserDefaults(suiteName: suite)!)
        let item = LoginItem(state: { [weak self] in self?.loginOn == true ? .on : .off },
                             set: { [weak self] on in self?.loginOn = on })
        let model = FirstRunModel(progress: progress, sandboxed: sandboxed, login: login ? item : nil,
                                  home: "/Users/example")
        let file = self.url
        let store = vault
        model.open = {
            try SettingsDocument(url: file, mic: nil, environment: [:], vault: store, sandboxed: sandboxed)
        }
        model.canSave = { [weak self] in self?.idle ?? false }
        model.chooseFolder = { [weak self] _, _ in self?.folder }
        model.chooseFile = { [weak self] _ in self?.file }
        model.bookmark = { Data($0.path.utf8).base64EncodedString() }
        model.microphoneState = { .notAsked }
        model.requestMicrophone = {}
        model.notificationState = { .allowed }
        model.requestNotifications = {}
        model.openURL = { _ in }
        model.announce = { [weak self] in self?.announced.append($0) }
        model.close = { [weak self] in self?.closed += 1 }
        model.relaunch = { [weak self] in self?.relaunched += 1 }
        model.load()
        return model
    }
}

@MainActor @Suite struct FirstRunModelTests {
    @Test func sandboxedSetupSavesFoldersKeysAndChoicesStepByStep() throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model(sandboxed: true, login: true)
        #expect(model.steps == [.welcome, .folders, .processing, .permissions, .login, .done])
        #expect(model.step == .welcome && model.primaryTitle == "Get Started")
        model.advance()
        #expect(model.step == .folders && model.recordings.isEmpty && !model.needsRestart)

        let recordings = fixture.root.appendingPathComponent("Meetings")
        for name in ["2026-01-05-0900-standup", "2026-01-06-1400"] {
            let dir = recordings.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: dir.appendingPathComponent("meta.json"))
        }
        let before = try FileManager.default.subpathsOfDirectory(atPath: recordings.path).sorted()
        model.pick("recordings_dir")
        #expect(model.recordings.isEmpty)
        fixture.folder = recordings
        model.pick("recordings_dir")
        #expect(model.recordings == recordings.path && model.found == 2 && model.needsRestart)
        fixture.folder = fixture.root.appendingPathComponent("Vault")
        model.pick("notes_dir")
        model.reset("notes_dir")
        #expect(model.notes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))

        fixture.idle = false
        model.advance()
        #expect(model.step == .folders && model.error == SettingsError.busy.rawValue)
        #expect(fixture.announced == [SettingsError.busy.rawValue])
        fixture.idle = true
        model.advance()
        #expect(model.step == .processing && model.error == nil)
        #expect(fixture.config.folder("recordings_dir")?.path == recordings.path && fixture.config.folder("notes_dir") == nil)
        let json = try #require(fixture.config.json)
        #expect((json["mac_bookmarks"] as? [String: String])?["recordings_dir"] == Data(recordings.path.utf8).base64EncodedString())
        #expect(try FileManager.default.subpathsOfDirectory(atPath: recordings.path).sorted() == before)

        #expect(model.choice.keys == [.xai])
        model.typed[.xai] = "xai key with spaces"
        #expect(!model.canContinue && model.verdict(.xai)?.blocks == true)
        model.typed[.xai] = "xai-synthetic-0123456789abcdef"
        model.choice.summary = .anthropic
        #expect(model.canContinue && model.choice.keys == [.xai, .anthropic])
        model.advance()
        #expect(model.step == .permissions)
        #expect(fixture.keychain == ["xai-synthetic-0123456789abcdef"])
        #expect(try String(contentsOf: fixture.url, encoding: .utf8).contains("xai-synthetic") == false)
        #expect(fixture.config.summaryDestination == .anthropic && fixture.config.transcriptionEnabled)
        #expect(model.saved == [.xai] && model.typed.isEmpty)

        model.back()
        #expect(model.step == .processing)
        model.advance()
        model.advance()
        #expect(model.step == .login)
        model.setLogin(true)
        #expect(fixture.loginOn && model.loginState == .on)
        model.advance()
        #expect(model.step == .done && model.primaryTitle == "Restart Quilla" && model.progress.step == .done)
        #expect(!model.progress.completed && fixture.closed == 0)
        fixture.idle = false
        model.advance()
        #expect(model.error == SettingsError.busy.rawValue && fixture.relaunched == 0 && fixture.closed == 0)
        #expect(!model.progress.completed)
        fixture.idle = true
        model.advance()
        #expect(model.progress.completed && fixture.closed == 1 && fixture.relaunched == 1)
    }

    @Test func setupResumesWhereItStoppedAndSkipEndsIt() throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        var model = fixture.model(sandboxed: false)
        #expect(model.steps == [.welcome, .folders, .processing, .permissions, .done])
        model.advance()
        model.advance()
        #expect(model.step == .processing)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        model.choice.transcription = .off
        model = fixture.model(sandboxed: false)
        #expect(model.step == .processing && model.choice.transcription == .xai)
        model.typed[.xai] = "typed then hidden"
        model.choice.transcription = .parakeet
        model.choice.summary = .off
        #expect(model.choice.keys.isEmpty && model.canContinue)
        model.advance()
        #expect(model.step == .permissions && model.error == nil && fixture.keychain.isEmpty)
        #expect(fixture.config.transcriptionEngine == "parakeet" && fixture.config.summaryDestination == .disabled)
        model.skip()
        #expect(model.progress.completed && fixture.closed == 1 && fixture.relaunched == 0)
        #expect(!model.progress.opensAtLaunch(config: .missing, hidden: false))

        model = fixture.model(sandboxed: false)
        #expect(model.step == .welcome && model.choice.transcription == .parakeet && model.choice.summary == .off)
        #expect(model.primaryTitle == "Get Started" && !model.needsRestart)
    }

    @Test func sandboxFolderSuggestionsUseRealHomeAndWaitForAGrant() throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model(sandboxed: true)
        let old = fixture.root.appendingPathComponent("old.json")
        fixture.file = old
        try Data(#"{"recordings_dir":"~/Meetings","notes_dir":"~/Vault","summary":null}"#.utf8).write(to: old)
        model.chooseImport()
        let plan = try #require(model.plan)
        #expect(plan.suggestsFolders && !plan.importsAnything)
        model.applyImport()
        #expect(model.step == .folders && model.suggestedRecordings == "/Users/example/Meetings")
        #expect(model.suggestedNotes == "/Users/example/Vault" && !model.needsRestart)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        fixture.folder = fixture.root.appendingPathComponent("Vault")
        model.pick("notes_dir")
        #expect(model.needsRestart)
        model.advance()
        #expect(model.needsRestart && model.step == .processing)
        #expect(fixture.config.folder("notes_dir")?.path == fixture.folder?.path)
        #expect(fixture.config.folder("recordings_dir") == nil)
    }

    @Test func importingDetectionRequiresRestartAndPreservesUnspecifiedOptions() throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        try Data(#"{"mic_voice_processing":true,"meeting_detect":true,"summary":{"enabled":false}}"#.utf8).write(to: fixture.url)
        let model = fixture.model(sandboxed: true)
        let old = fixture.root.appendingPathComponent("old.json")
        fixture.file = old
        try Data(#"{"meeting_detect":false,"summary":null}"#.utf8).write(to: old)
        model.chooseImport()
        let plan = try #require(model.plan)
        #expect(plan.values.voice && !plan.values.summarize)
        model.applyImport()
        #expect(!fixture.config.meetingDetect && model.needsRestart)
    }

    @Test func grantingTheSamePathAgainStillNeedsARestart() throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        let folder = fixture.root.appendingPathComponent("Meetings")
        fixture.folder = folder
        try JSONSerialization.data(withJSONObject: [
            "recordings_dir": folder.path, "mac_bookmarks": ["recordings_dir": "b2xk"]
        ]).write(to: fixture.url)
        let model = fixture.model(sandboxed: true)
        #expect(!model.needsRestart)
        model.advance()
        model.pick("recordings_dir")
        model.advance()
        #expect(model.step == .processing && model.needsRestart)
    }

    @Test func restartRefusedIfBusyAfterConfirmation() {
        var declined = false
        Relaunch.now(whenIdle: { false }, failed: { declined = true })
        #expect(declined)
    }

    @Test func concurrentSettingsChangeStopsImportAndFolderSave() throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model(sandboxed: true)
        let old = fixture.root.appendingPathComponent("old.json")
        fixture.file = old
        try JSONSerialization.data(withJSONObject: ["api_keys": ["xai": "xai-imported-0123456789abcdef"]]).write(to: old)
        model.chooseImport()
        #expect(model.plan?.importsAnything == true)
        let other = Data(#"{"transcription":{"enabled":false}}"#.utf8)
        try other.write(to: fixture.url)
        model.applyImport()
        #expect(model.error == SettingsError.conflict.rawValue && fixture.keychain.isEmpty)
        model.cancelImport()
        model.advance()
        model.advance()
        #expect(model.step == .folders && model.error == SettingsError.conflict.rawValue)
        #expect(try Data(contentsOf: fixture.url) == other)
    }

    @Test func importedSettingsArePreviewedThenSavedOnlyWhenConfirmed() throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model(sandboxed: true)
        let old = fixture.root.appendingPathComponent("old.json")
        fixture.file = old
        try Data("{ not json".utf8).write(to: old)
        model.chooseImport()
        #expect(model.plan == nil && model.error == ConfigImport.Failure.notSettings.message)

        let key = "xai-imported-0123456789abcdef"
        try JSONSerialization.data(withJSONObject: [
            "recordings_dir": "/Users/example/Meetings", "api_keys": ["xai": key],
            "transcription": ["language": "fr"], "summary": ["enabled": false],
        ]).write(to: old)
        let original = try Data(contentsOf: old)
        model.chooseImport()
        let plan = try #require(model.plan)
        #expect(model.error == nil && plan.importsAnything)
        #expect(!model.canContinue)
        model.advance()
        #expect(model.step == .welcome && model.plan != nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path) && fixture.keychain.isEmpty)
        model.cancelImport()
        #expect(model.plan == nil && fixture.keychain.isEmpty && model.canContinue)

        model.chooseImport()
        model.applyImport()
        #expect(model.imported && model.plan == nil && model.step == .folders)
        #expect(fixture.keychain == [key] && model.saved == [.xai])
        #expect(model.suggestedRecordings == "/Users/example/Meetings" && model.recordings.isEmpty)
        #expect(model.display("/Users/example/Meetings") == "~/Meetings")
        #expect(fixture.config.transcriptionLanguage == "fr" && fixture.config.summaryDestination == .disabled)
        #expect(model.choice.summary == .off)
        #expect(try Data(contentsOf: old) == original)
        #expect(try String(contentsOf: fixture.url, encoding: .utf8).contains(key) == false)
    }

    @Test func permissionsAreOnlyRequestedByAnExplicitAction() async throws {
        let fixture = try SetupFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model(sandboxed: false)
        let asked = Mutex(0)
        let granted = Mutex(false)
        model.microphoneState = { granted.withLock { $0 } ? .allowed : .notAsked }
        model.requestMicrophone = {
            asked.withLock { $0 += 1 }
            granted.withLock { $0 = true }
        }
        var opened: [URL] = []
        model.openURL = { opened.append($0) }
        await model.refreshPermissions()
        #expect(model.microphone == .notAsked && model.notifications == .allowed && asked.withLock({ $0 }) == 0)
        await model.allowMicrophone()
        #expect(model.microphone == .allowed && asked.withLock({ $0 }) == 1)
        model.openSettings(.privacy("Privacy_ScreenCapture"))
        #expect(opened.map(\.absoluteString) == ["x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"])
    }
}

/// Renders every setup step, light and dark, with synthetic state.
@MainActor func renderFirstRun(into directory: URL) async throws {
    let fixture = try SetupFixture()
    defer { fixture.cleanUp() }
    let model = fixture.model(sandboxed: true, login: true)
    let window = FirstRunWindow()
    window.prepare(model)
    let panel = try #require(window.window)
    let view = try #require(panel.contentView)
    func render(_ name: String, dark: Bool) async throws {
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("\(name).png"))
    }

    let old = fixture.root.appendingPathComponent("old.json")
    try JSONSerialization.data(withJSONObject: [
        "recordings_dir": "/Users/example/Recordings", "notes_dir": "/Users/example/Documents/Notes",
        "api_keys": ["xai": "xai-synthetic-0123456789abcdef"], "mac_keychain": ["anthropic": UUID().uuidString],
        "transcription": ["key_terms": ["Quilla", "Plume"]], "summary": ["provider": "anthropic"],
        "dictation": ["enabled": true],
    ]).write(to: old)
    try await render("setup-welcome", dark: false)
    fixture.file = old
    model.chooseImport()
    try await render("setup-import", dark: false)
    try await render("setup-import-dark", dark: true)
    model.applyImport()
    try await render("setup-folders", dark: false)
    let recordings = fixture.root.appendingPathComponent("Recordings")
    for index in 1...3 {
        let dir = recordings.appendingPathComponent("2026-01-0\(index)-0900")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("meta.json"))
    }
    fixture.folder = recordings
    model.pick("recordings_dir")
    try await render("setup-folders-chosen-dark", dark: true)
    model.advance()
    #expect(model.step == .processing)
    try await render("setup-processing", dark: false)
    model.typed[.anthropic] = "not an anthropic key"
    try await render("setup-processing-invalid-dark", dark: true)
    model.typed[.anthropic] = "sk-ant-synthetic-0123456789abcdef"
    model.advance()
    #expect(model.step == .permissions)
    try await render("setup-permissions", dark: false)
    try await render("setup-permissions-dark", dark: true)
    model.advance()
    try await render("setup-login", dark: false)
    model.advance()
    #expect(model.step == .done)
    try await render("setup-done", dark: false)
    try await render("setup-done-dark", dark: true)
    panel.close()
    #expect(window.window == nil)
}
