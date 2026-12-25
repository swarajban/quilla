import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import quill

private final class MemoryStore: CredentialStore {
    let items = Mutex<[UUID: String]>([:])
    let fail = Mutex(false)

    func read(_ id: UUID, for name: String) -> String? {
        items.withLock { $0[id] }
    }

    func add(_ value: String, id: UUID, for name: String) throws {
        if fail.withLock({ $0 }) { throw SettingsError.keychain }
        items.withLock { $0[id] = value }
    }

    func remove(_ id: UUID, for name: String) {
        items.withLock { $0[id] = nil }
    }
}

private final class SettingsFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let vault = MemoryStore()
    var url: URL { root.appendingPathComponent("config.json") }
    var mic: String?

    init(_ object: [String: Any]? = nil) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let object { try JSONSerialization.data(withJSONObject: object).write(to: url) }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func open(_ env: [String: String] = [:], sandbox: Bool = false) throws -> SettingsDocument {
        try SettingsDocument(url: url, mic: mic, environment: env, vault: vault, sandboxed: sandbox)
    }

    func save(_ doc: SettingsDocument, _ draft: SettingsValues, idle: Bool = true) throws {
        let failed = try doc.save(draft, currentMic: mic, idle: idle) { mic = $0 }
        #expect(!failed)
    }
}

@Suite struct SettingsTests {
    @Test func roundTrip() throws {
        let original = UUID().uuidString
        let fixture = try SettingsFixture(["recordings_dir": "~/Old", "api_keys": ["xai": original],
            "transcription": ["unknown": [1, 2, 3]], "future": ["untouched": true]])
        let doc = try fixture.open()
        try fixture.save(doc, doc.initial)
        #expect(try Data(contentsOf: fixture.url) == doc.file.original)
        var draft = doc.initial
        draft.recordings = "~/Meetings"
        draft.notes = "/Volumes/Notes"
        draft.mic = "usb"
        draft.voice = true
        draft.detection = false
        draft.transcribe = false
        draft.engine = "parakeet"
        draft.stream = false
        draft.terms = "éclair\nQuilla"
        draft.language = "fr"
        draft.summarize = false
        draft.provider = "anthropic"
        draft.model = "custom"
        draft.prompt = "Write decisions first."
        draft.dictate = true
        draft.hook.value = "example-hook"
        try fixture.save(doc, draft)
        let result = try fixture.open()
        let json = result.file.json
        #expect(result.hasHook)
        draft.hook = SecretEdit()
        #expect(result.initial == draft)
        let preserved = Credential.xai.fileValue(in: json) == original
        #expect(preserved)
        #expect((json["transcription"] as? [String: Any])?["unknown"] as? [Int] == [1, 2, 3])
        #expect((json["future"] as? [String: Bool])?["untouched"] == true)
        #expect(try FileManager.default.attributesOfItem(atPath: fixture.url.path)[.posixPermissions] as? Int == 0o600)
        #expect(fixture.vault.items.withLock { $0.isEmpty })
    }

    @Test func credentials() throws {
        let fixture = try SettingsFixture(["api_keys": ["xai": UUID().uuidString]])
        let value = UUID().uuidString
        let env = UUID().uuidString
        let doc = try fixture.open(["XAI_API_KEY": env])
        #expect(doc.status(.xai).contains("XAI_API_KEY"))
        #expect(doc.initial.credentials.isEmpty)
        var draft = doc.initial
        draft.credentials[.xai] = SecretEdit(value: value)
        draft.credentials[.anthropic] = SecretEdit(value: UUID().uuidString)
        try fixture.save(doc, draft)
        let saved = try fixture.open()
        let json = saved.file.json
        #expect(Credential.xai.fileValue(in: json) == nil)
        let clean = try Data(contentsOf: fixture.url).range(of: Data(value.utf8)) == nil
        #expect(clean)
        for (environment, expected) in [(["XAI_API_KEY": env], env), (["XAI_API_KEY": ""], value), ([:], value)] {
            let correct = Credential.xai.resolve(in: json, environment: environment, store: fixture.vault) == expected
            #expect(correct)
        }
        var replace = saved.initial
        replace.credentials[.xai] = SecretEdit(value: UUID().uuidString)
        replace.credentials[.anthropic] = SecretEdit(clear: true)
        fixture.vault.fail.withLock { $0 = true }
        #expect(throws: SettingsError.keychain) { try fixture.save(saved, replace) }
        #expect(try Data(contentsOf: fixture.url) == saved.file.original)
        fixture.vault.fail.withLock { $0 = false }
        try fixture.save(saved, replace)
        #expect(fixture.vault.items.withLock { $0.count } == 1)
        let final = try fixture.open()
        #expect(!final.has(.anthropic) && final.has(.xai))
        #expect(Credential.xai.reference(in: json) != Credential.xai.reference(in: final.file.json))
    }

    @Test func syncBoundaries() throws {
        let token = UUID().uuidString
        let fixture = try SettingsFixture(["library": ["base_url": "https://one.invalid", "device_token": token]])
        let doc = try fixture.open()
        var draft = doc.initial
        draft.endpoint = "https://two.invalid"
        #expect(throws: SettingsError.destination) { try fixture.save(doc, draft) }
        draft.credentials[.device_token] = SecretEdit(value: token)
        #expect(throws: SettingsError.destination) { try fixture.save(doc, draft) }
        draft.credentials[.device_token] = SecretEdit(value: UUID().uuidString)
        for override in ["", UUID().uuidString] {
            let other = try fixture.open(["QUILL_LIBRARY_TOKEN": override])
            #expect(throws: SettingsError.override) { try fixture.save(other, draft) }
        }
        draft.sync = true
        for invalid in ["http://two.invalid", "https://two.invalid?x=1", "https://u@two.invalid"] {
            draft.endpoint = invalid
            #expect(throws: SettingsError.endpoint) { try fixture.save(doc, draft) }
        }
        draft.endpoint = "https://two.invalid"
        try fixture.save(doc, draft)
        let json = try fixture.open().file.json
        let saved = Credential.device_token.resolve(in: json, environment: [:], store: fixture.vault)
        let config = LibraryConfig(json["library"] as? [String: Any], tokenOverride: saved)
        #expect(config.destination?.host == "two.invalid")
        let changed = saved != nil && saved != token
        #expect(changed)
    }

    @Test func credentialRoles() throws {
        let fixture = try SettingsFixture()
        let doc = try fixture.open()
        let shared = UUID().uuidString
        for provider in [Credential.xai, .anthropic] {
            var draft = doc.initial
            draft.credentials[.device_token] = SecretEdit(value: shared)
            draft.credentials[provider] = SecretEdit(value: shared)
            #expect(throws: SettingsError.credentialRole) { try fixture.save(doc, draft) }
            draft.credentials[provider] = nil
            let overridden = try fixture.open([provider.variable: shared])
            #expect(throws: SettingsError.credentialRole) { try fixture.save(overridden, draft) }
            draft.credentials = [provider: SecretEdit(value: shared)]
            let tokenOverride = try fixture.open(["QUILL_LIBRARY_TOKEN": shared])
            #expect(throws: SettingsError.credentialRole) { try fixture.save(tokenOverride, draft) }
        }
        for prefix in ["XAI-", "sk-ant-"] {
            var draft = doc.initial
            draft.credentials[.device_token] = SecretEdit(value: prefix + UUID().uuidString)
            #expect(throws: SettingsError.credentialRole) { try fixture.save(doc, draft) }
        }
        #expect(fixture.vault.items.withLock { $0.isEmpty })
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))

        var provider = doc.initial
        provider.credentials[.xai] = SecretEdit(value: shared)
        try fixture.save(doc, provider)
        let saved = try fixture.open(["XAI_API_KEY": UUID().uuidString])
        var token = saved.initial
        token.credentials[.device_token] = SecretEdit(value: shared)
        #expect(throws: SettingsError.credentialRole) { try fixture.save(saved, token) }
        #expect(fixture.vault.items.withLock { $0.count } == 1)
        #expect(try Data(contentsOf: fixture.url) == saved.file.original)
    }

    @Test func legacyCollisionCannotEnableSyncButAllowsUnrelatedChanges() throws {
        let shared = UUID().uuidString
        let fixture = try SettingsFixture(["api_keys": ["anthropic": shared],
            "library": ["device_token": shared, "base_url": "https://library.invalid"]])
        let doc = try fixture.open()
        var draft = doc.initial
        draft.sync = true
        #expect(throws: SettingsError.credentialRole) { try fixture.save(doc, draft) }
        draft.sync = false
        draft.voice = true
        try fixture.save(doc, draft)
        var json = try fixture.open().file.json
        var library = try #require(json["library"] as? [String: Any])
        library["enabled"] = true
        json["library"] = library
        #expect(Config.library(json: json, environment: [:], store: fixture.vault).destination == nil)
        json["api_keys"] = nil
        #expect(Config.library(json: json, environment: ["XAI_API_KEY": shared], store: fixture.vault).destination == nil)
        #expect(Config.library(json: json, environment: [:], store: fixture.vault).destination != nil)
    }

    @Test func invalidAndConflictingEdits() throws {
        let fixture = try SettingsFixture()
        let doc = try fixture.open()
        var draft = doc.initial
        draft.recordings = "relative"
        #expect(throws: SettingsError.folder) { try fixture.save(doc, draft) }
        draft.recordings = "~/Archive"
        draft.terms = String(repeating: "x", count: 51)
        #expect(throws: SettingsError.terms) { try fixture.save(doc, draft) }
        draft.terms = ""
        draft.credentials[.xai] = SecretEdit(value: UUID().uuidString)
        #expect(throws: SettingsError.busy) { try fixture.save(doc, draft, idle: false) }
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        try fixture.save(doc, draft)
        #expect(throws: SettingsError.conflict) { try fixture.save(doc, draft) }
        let reopened = try fixture.open()
        for malformed in ["{", "[]", #"{"summary":false}"#, #"{"library":{"enabled":1}}"#] {
            try Data(malformed.utf8).write(to: fixture.url)
            #expect(throws: SettingsError.malformed) { _ = try fixture.open() }
            #expect(throws: SettingsError.conflict) { try fixture.save(reopened, draft) }
            #expect(try Data(contentsOf: fixture.url) == Data(malformed.utf8))
        }
        #expect(fixture.vault.items.withLock { $0.count } == 1)
    }

    @Test func doctorReportsASettingsFileItCannotUse() throws {
        #expect(DoctorReport.checkConfiguration(nil) == nil)
        let check = try #require(DoctorReport.checkConfiguration(.value("summary.enabled")))
        #expect(DoctorReport.allOK([check]))
        guard case .warn(let message) = check.status else {
            Issue.record("A settings problem must be reported without blocking recording")
            return
        }
        #expect(message.contains("summary.enabled") && message.contains("off"))
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Recordings")
        #expect(ConfigProblem.syntax.notice(recordings: root).contains("new recordings are kept in ~/Recordings"))
    }

    @Test func sandboxFolders() throws {
        let fixture = try SettingsFixture()
        let doc = try fixture.open(sandbox: true)
        var draft = doc.initial
        draft.recordings = "/Recordings"
        draft.notes = "/Notes"
        #expect(throws: SettingsError.bookmark) { try fixture.save(doc, draft) }
        draft.bookmarks = ["recordings_dir": Data("R".utf8).base64EncodedString(),
                           "notes_dir": Data("N".utf8).base64EncodedString()]
        try fixture.save(doc, draft)
        let json = try fixture.open(sandbox: true).file.json
        let access = FolderAccess(json: json) { data, stale in
            stale = data == Data("N".utf8)
            return fixture.root.appendingPathComponent(String(decoding: data, as: UTF8.self))
        }
        #expect(!access.failed && access.stale)
        #expect(access.recordings?.lastPathComponent == "R" && access.notes?.lastPathComponent == "N")
        let denied = FolderAccess(json: json) { _, _ in throw SettingsError.bookmark }
        #expect(denied.failed && denied.recordings == nil && denied.notes == nil)
        let notesLost = FolderAccess(json: json) { data, _ in
            guard data == Data("R".utf8) else { throw SettingsError.bookmark }
            return fixture.root
        }
        #expect(notesLost.recordings == fixture.root && notesLost.notes == nil && notesLost.notesUnavailable)
        #expect(notesLost.guidance?.contains("mirroring paused") == true)
        let warning = try #require(DoctorReport.checkFolderAccess(notesLost))
        #expect(DoctorReport.allOK([warning]))
        let recordingsLost = FolderAccess(json: json) { data, _ in
            guard data == Data("N".utf8) else { throw SettingsError.bookmark }
            return fixture.root
        }
        #expect(recordingsLost.recordingsUnavailable && recordingsLost.notes == fixture.root)
        let failure = try #require(DoctorReport.checkFolderAccess(recordingsLost))
        #expect(!DoctorReport.allOK([failure]))
    }

    @Test func recordOnlySurvivesResumeAndRelaunch() throws {
        let fixture = try SettingsFixture()
        let session = try RecordingSession(root: fixture.root, policy: .recordOnly, summary: .xai,
            sync: .enabled(baseURL: URL(string: "https://library.invalid")!, token: UUID().uuidString))
        session.stop()
        let dir = session.dir
        let resumed = try RecordingSession(resumeInto: dir, policy: .recordOnly, summary: .disabled, sync: .disabled)
        resumed.stop()
        let meta = try SessionMeta.read(from: dir)
        #expect(meta.policy == .recordOnly && meta.tracks.count == 4)
        #expect(meta.allowedSummary(current: .xai) == nil)
        let json = try JSONSerialization.jsonObject(with: meta.snapshot) as? [String: Any]
        #expect(json?["library"] == nil)
        for policy in [TranscriptionPolicy.xai, .parakeet] {
            #expect(TranscriptionCoordinator.pending([dir], policy: policy).isEmpty)
            #expect(!policy.permits(meta.policy))
            #expect(throws: RecordingSession.ResumeError.incompatiblePolicy) {
                _ = try RecordingSession(resumeInto: dir, policy: policy, summary: .disabled, sync: .disabled)
            }
        }
        #expect(meta.isCurrent(in: dir))
    }

    @Test func mixedResumePreservesExistingFiles() throws {
        let fixture = try SettingsFixture()
        let session = try RecordingSession(root: fixture.root, policy: .xai, summary: .disabled, sync: .disabled)
        session.stop()
        let dir = session.dir
        let meta = try SessionMeta.read(from: dir)
        let artifacts = ["transcript.json", "transcript.md", "summary.md", "mic.caf", "system.caf"]
        for file in artifacts { try Data(file.utf8).write(to: dir.appendingPathComponent(file)) }
        for policy in [TranscriptionPolicy.recordOnly, .parakeet] {
            #expect(throws: RecordingSession.ResumeError.incompatiblePolicy) {
                _ = try RecordingSession(resumeInto: dir, policy: policy, summary: .disabled, sync: .disabled)
            }
        }
        #expect(meta.isCurrent(in: dir))
        for file in artifacts { #expect(try Data(contentsOf: dir.appendingPathComponent(file)) == Data(file.utf8)) }
    }

    @Test func recoveryRespectsOriginalEngineAndLegacyFolders() throws {
        let fixture = try SettingsFixture()
        let local = try RecordingSession(root: fixture.root, policy: .parakeet, summary: .disabled, sync: .disabled)
        let cloud = try RecordingSession(root: fixture.root, policy: .xai, summary: .disabled, sync: .disabled)
        local.stop()
        cloud.stop()
        let entries = [local.dir, cloud.dir]
        #expect(TranscriptionCoordinator.pending(entries, policy: .parakeet) == [local.dir])
        #expect(TranscriptionCoordinator.pending(entries, policy: .xai) == [cloud.dir])
        #expect(TranscriptionCoordinator.pending(entries, policy: .recordOnly).isEmpty)
        let metadata = local.dir.appendingPathComponent("meta.json")
        try Data(#"{"files":{"mic":"mic.caf"}}"#.utf8).write(to: metadata)
        #expect(TranscriptionCoordinator.pending([local.dir], policy: .xai) == [local.dir])
        #expect(try SessionMeta.read(from: local.dir).allowedSummary(current: .anthropic) == nil)
        try Data(#"{"files":{},"transcription_policy":"unknown"}"#.utf8).write(to: metadata)
        #expect(TranscriptionCoordinator.pending([local.dir], policy: .xai).isEmpty)
    }

    @Test func summaryRecipientCannotChangeOnResumeOrRecovery() throws {
        let fixture = try SettingsFixture()
        let destinations: [SummaryDestination] = [.disabled, .xai, .anthropic]
        for original in destinations {
            let session = try RecordingSession(root: fixture.root, policy: .parakeet, summary: original, sync: .disabled)
            session.stop()
            let dir = session.dir
            #expect(TranscriptionCoordinator.pending([dir], policy: .parakeet) == [dir])
            let meta = try SessionMeta.read(from: dir)
            #expect(meta.summary == original)
            let prior = dir.appendingPathComponent("transcript.json")
            try Data("local".utf8).write(to: prior)
            for current in destinations {
                let allowed = current == original && current != .disabled
                #expect(meta.allowedSummary(current: current) == (allowed ? original : nil))
                if current != original {
                    #expect(throws: RecordingSession.ResumeError.incompatiblePolicy) {
                        _ = try RecordingSession(resumeInto: dir, policy: .parakeet, summary: current, sync: .disabled)
                    }
                }
            }
            #expect(meta.isCurrent(in: dir))
            #expect(try Data(contentsOf: prior) == Data("local".utf8))
            let resumed = try RecordingSession(resumeInto: dir, policy: .parakeet, summary: original, sync: .disabled)
            #expect(resumed.summary == original)
        }
    }

    @MainActor @Test func sectionsFromOtherFeatures() {
        let id = UUID().uuidString
        SettingsSections.add(id, to: .summary, title: "First") { Text("One") }
        SettingsSections.add(id, to: .recording, title: "Second") { Text("Two") }
        #expect(SettingsSections.all.filter { $0.id == id }.count == 1)
        #expect(SettingsSections.sections(in: .summary).allSatisfy { $0.id != id })
        let moved = SettingsSections.sections(in: .recording).first(where: { $0.id == id })
        #expect(moved?.title == "Second")
        SettingsSections.remove(id)
        #expect(SettingsSections.all.allSatisfy { $0.id != id })
    }

    @MainActor @Test func diagnosticsDoesNotInventStorageCounts() async {
        let model = DiagnosticsModel()
        model.gather = {
            var facts = DiagnosticFacts()
            facts.recordings = .init(path: "/Recordings", usable: true)
            return facts
        }
        await model.refresh()
        #expect(model.current?.report().contains("Couldn’t measure") == true)
        model.gather = { DiagnosticFacts() }
        model.usage = {
            Issue.record("Do not scan an unavailable folder")
            return (nil, nil)
        }
        await model.refresh()
        #expect(model.current?.report().contains("Measuring…") == false)
    }

    @MainActor @Test func diagnosticsLeadToTheFix() async throws {
        let fixture = try SettingsFixture()
        let editor = SettingsEditor(document: try fixture.open(), inputs: [], rootOverride: false)
        let vault = fixture.vault
        editor.diagnostics.gather = {
            var facts = DiagnosticFacts()
            facts.recordings = DiagnosticFacts.Folder(path: "/Recordings", usable: true)
            facts.microphone = .denied
            facts.read(ConfigSnapshot(state: .ready(["library": ["enabled": true]])), environment: [:], store: vault)
            return facts
        }
        editor.diagnostics.usage = { (DiagnosticFacts.Storage(meetings: 3, bytes: 2_000_000), nil) }
        await editor.diagnostics.refresh()
        let diagnostics = try #require(editor.diagnostics.current)
        #expect(diagnostics.needsAttention == 4)
        let fixes = diagnostics.sections.flatMap(\.rows).compactMap(\.fix)
        #expect(fixes.count == 5)
        var opened: [String] = []
        editor.openURL = { opened.append($0.absoluteString) }
        for fix in fixes {
            editor.pane = .diagnostics
            editor.open(fix)
            if case .pane(let title) = fix {
                #expect(editor.pane == SettingsPane(rawValue: title) && editor.pane != .diagnostics)
            } else {
                #expect(editor.pane == .diagnostics)
            }
        }
        #expect(opened == ["x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                           "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"])
        editor.open(.notifications)
        #expect(opened.last == "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        editor.diagnostics.copy(to: pasteboard)
        #expect(editor.diagnostics.copied)
        let report = try #require(pasteboard.string(forType: .string))
        #expect(report.hasPrefix("Quilla diagnostics\n") && report.contains("3 meetings"))
        #expect(DiagnosticsView.verdict(0).contains("in place") && DiagnosticsView.verdict(2).hasPrefix("2 things"))
    }

    @MainActor @Test func nativeSettings() async throws {
        guard let path = ProcessInfo.processInfo.environment["QUILL_SETTINGS_RENDER_DIR"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        SettingsSections.add("render-check", to: .advanced, title: "Added by another feature") {
            Toggle("Applies immediately", isOn: .constant(true))
        }
        defer { SettingsSections.remove("render-check") }
        let fixture = try SettingsFixture(["api_keys": ["xai": UUID().uuidString], "notes_dir": "~/Documents/Notes",
                                           "library": ["base_url": "https://library.example.com"]])
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let library = MeetingLibrary(root: fixture.root)
        library.readOnly = true
        let delegate = MacApplication(library: library, background: true)
        delegate.installMenus()
        let editor = SettingsEditor(document: try fixture.open(), inputs: [], rootOverride: false)
        let vault = fixture.vault
        editor.diagnostics.gather = {
            var facts = DiagnosticFacts()
            facts.version = "1.0"
            facts.build = "42"
            facts.system = "macOS 15.5"
            facts.home = "/Users/example"
            facts.microphone = .allowed
            facts.notifications = .denied
            facts.recordings = DiagnosticFacts.Folder(path: "/Users/example/Recordings", usable: true)
            facts.notes = DiagnosticFacts.Folder(path: "/Users/example/Documents/Notes", usable: true)
            let json: [String: Any] = ["api_keys": ["xai": "synthetic"], "summary": ["provider": "anthropic"]]
            facts.read(ConfigSnapshot(state: .ready(json)), environment: [:], store: vault)
            return facts
        }
        editor.diagnostics.usage = { (DiagnosticFacts.Storage(meetings: 128, bytes: 6_400_000_000), nil) }
        let settings = SettingsWindow(rootOverride: false)
        settings.readMic = { nil }
        settings.setMic = { _ in Issue.record("Unexpected microphone write") }
        delegate.openSettings = { settings.prepare(editor) }
        let item = try #require(app.mainMenu?.item(withTitle: "Quilla")?.submenu?.item(withTitle: "Settings…"))
        #expect(item.keyEquivalent == "," && item.keyEquivalentModifierMask == .command)
        #expect(app.sendAction(try #require(item.action), to: item.target, from: item))
        let window = try #require(settings.window)
        let view = try #require(window.contentView)
        func render(_ name: String, dark: Bool) async throws {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await Task.sleep(for: .milliseconds(200))
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent("\(name).png"))
        }
        for pane in SettingsPane.allCases {
            editor.pane = pane
            try await render("\(pane)", dark: [.recording, .summary, .sync].contains(pane))
            if [.diagnostics, .about].contains(pane) { try await render("\(pane)-dark", dark: true) }
        }
        #expect(editor.diagnostics.current?.needsAttention == 1)
        var answers = [false, true]
        settings.confirmDiscard = { answers.removeFirst() }
        editor.draft.voice = true
        editor.save()
        #expect(editor.error == SettingsError.busy.rawValue)
        editor.draft.detection = false
        #expect(editor.error == nil)
        #expect(!settings.windowShouldClose(window) && answers == [true])
        answers = [false, true]
        editor.close()
        #expect(settings.window != nil && answers == [true])
        editor.close()
        #expect(settings.window == nil && answers.isEmpty)
        settings.confirmDiscard = {
            Issue.record("A window with nothing unsaved must close without asking")
            return true
        }
        #expect(try fixture.open().initial.voice == false)
        let next = SettingsEditor(document: try fixture.open(), inputs: [], rootOverride: false)
        settings.prepare(next)
        settings.canSave = { true }
        var offered: [[String]] = []
        settings.offerRestart = { offered.append($0); return false }
        next.draft.voice = true
        next.save()
        #expect(try fixture.open().initial.voice == true)
        #expect(settings.window == nil && offered.isEmpty)
        let last = SettingsEditor(document: try fixture.open(), inputs: [], rootOverride: false)
        settings.prepare(last)
        last.draft.detection.toggle()
        last.save()
        #expect(settings.window == nil && offered == [["meeting detection"]])
        try await renderFirstRun(into: directory)
    }
}
