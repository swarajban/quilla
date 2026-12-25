import Foundation
import Testing
@testable import quill

private struct EmptyStore: CredentialStore {
    func read(_ id: UUID, for name: String) -> String? { nil }
    func add(_ value: String, id: UUID, for name: String) throws {}
    func remove(_ id: UUID, for name: String) throws {}
}

private final class Vault: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [UUID: String] = [:]
    var values: [String] { lock.withLock { Array(items.values) } }
    func read(_ id: UUID, for name: String) -> String? { lock.withLock { items[id] } }
    func add(_ value: String, id: UUID, for name: String) throws { lock.withLock { items[id] = value } }
    func remove(_ id: UUID, for name: String) throws { lock.withLock { items[id] = nil } }
}

/// Throwaway defaults that leave no file behind.
private func defaults() -> UserDefaults {
    let name = "quilla-first-run-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@Suite struct FirstRunTests {
    @Test func setupOpensOnceOnAMacThatWasNeverSetUp() {
        let fresh = FirstRunProgress(defaults: defaults())
        #expect(fresh.step == .welcome && !fresh.completed)
        #expect(!fresh.opensAtLaunch(config: .missing, hidden: true))
        #expect(fresh.opensAtLaunch(config: .missing, hidden: false))
        fresh.step = .permissions
        #expect(fresh.step == .permissions)
        #expect(fresh.opensAtLaunch(config: .missing, hidden: false))
        fresh.finish()
        #expect(fresh.completed && fresh.step == .welcome)
        #expect(!fresh.opensAtLaunch(config: .missing, hidden: false))
        fresh.restart()
        #expect(!fresh.completed && fresh.opensAtLaunch(config: .missing, hidden: false))

        let existing = FirstRunProgress(defaults: defaults())
        #expect(!existing.opensAtLaunch(config: .ready(["meeting_detect": true]), hidden: false))
        #expect(existing.completed)

        let broken = FirstRunProgress(defaults: defaults())
        #expect(!broken.opensAtLaunch(config: .broken(.syntax), hidden: false))
        #expect(!broken.completed)

        // Once begun, setup comes back until it is finished, even though its
        // first saved step created the settings file.
        let begun = FirstRunProgress(defaults: defaults())
        #expect(!begun.started)
        begun.step = .processing
        #expect(begun.started && begun.opensAtLaunch(config: .ready(["recordings_dir": "/Meetings"]), hidden: false))
        #expect(!begun.completed && !begun.opensAtLaunch(config: .ready([:]), hidden: true))
        #expect(!begun.opensAtLaunch(config: .broken(.syntax), hidden: false) && !begun.completed)
        begun.finish()
        #expect(!begun.started && !begun.opensAtLaunch(config: .ready([:]), hidden: false))

        #expect(fresh.steps(loginAvailable: false) == [.welcome, .folders, .processing, .permissions, .done])
        #expect(fresh.steps(loginAvailable: true).contains(.login))
    }

    @Test func processingChoicesMapToSettingsAndSayWhatLeavesTheMac() throws {
        var values = try SettingsValues(json: [:], mic: nil)
        var choice = ProcessingChoice(values)
        #expect(choice.transcription == .xai && choice.summary == .xai && choice.keys == [.xai])
        #expect(choice.disclosure.contains("Audio goes to xAI") && choice.disclosure.contains("transcript goes to xAI"))
        #expect(choice.disclosure.contains("meeting notes"))

        choice.summary = .anthropic
        #expect(choice.keys == [.xai, .anthropic])
        values.model = "grok-custom"
        choice.apply(to: &values)
        #expect(values.provider == "anthropic" && values.model.isEmpty && values.summarize && values.transcribe)

        choice.transcription = .parakeet
        #expect(choice.keys == [.anthropic] && choice.disclosure.hasPrefix("Audio is transcribed on this Mac."))
        choice.summary = .off
        #expect(choice.keys.isEmpty && choice.disclosure.hasPrefix("Nothing leaves this Mac."))
        choice.apply(to: &values)
        #expect(values.engine == "parakeet" && !values.summarize && values.provider == "anthropic")

        // An unsupported provider means no summaries today. Passing through
        // setup must not turn it into xAI.
        var unsupported = try SettingsValues(json: ["summary": ["provider": "openai", "model": "gpt"]], mic: nil)
        let kept = ProcessingChoice(unsupported)
        #expect(kept.summary == .off && kept.keys == [.xai])
        kept.apply(to: &unsupported)
        #expect(!unsupported.summarize && unsupported.provider == "openai" && unsupported.model == "gpt")

        choice.transcription = .off
        choice.summary = .xai
        #expect(choice.keys.isEmpty && choice.disclosure == "Nothing leaves this Mac. Recordings stay as audio.")
        choice.apply(to: &values)
        #expect(!values.transcribe && values.engine == "parakeet")
        #expect(ProcessingChoice(values).transcription == .off)
    }

    @Test func keyShapesAreCheckedWithoutSendingAnything() {
        #expect(KeyFormat.check("", for: .xai) == nil)
        #expect(KeyFormat.check("xai-0123456789abcdefghij", for: .xai) == nil)
        #expect(KeyFormat.check("sk-ant-0123456789abcdefghij", for: .anthropic) == nil)
        #expect(KeyFormat.check("xai-abc def", for: .xai)?.blocks == true)
        #expect(KeyFormat.check("xai-abc\n", for: .xai)?.blocks == true)
        #expect(KeyFormat.check("sk-ant-0123456789abcdefghij", for: .xai)?.blocks == true)
        #expect(KeyFormat.check("xai-0123456789abcdefghij", for: .device_token)?.blocks == true)
        #expect(KeyFormat.check("0123456789abcdefghijklmn", for: .xai)?.blocks == false)
        #expect(KeyFormat.check("0123456789abcdefghijklmn", for: .anthropic)?.blocks == false)
        #expect(KeyFormat.check("xai-short", for: .xai)?.blocks == false)
        #expect(KeyFormat.check("device-1", for: .device_token) == nil)
    }

    @Test func importShowsWhatItFoundWithoutSecretsAndMovesKeysToKeychain() throws {
        let secrets = ["xai-file-secret-0123456789", "device-token-secret", "library.private.example",
                       "Private prompt naming people", "Codename Heron", "secret-hook"]
        let old: [String: Any] = [
            "recordings_dir": "~/Meetings", "notes_dir": "/Users/someone/Vault/Notes", "on_stop": secrets[5],
            "api_keys": ["xai": secrets[0]], "mac_keychain": ["anthropic": UUID().uuidString],
            "transcription": ["engine": "xai", "key_terms": [secrets[4], "Plume"], "language": "fr"],
            "summary": ["provider": "anthropic", "model": "custom-model", "prompt": secrets[3]],
            "library": ["enabled": true, "base_url": "https://\(secrets[2])", "device_token": secrets[1]],
            "dictation": ["enabled": true], "mic_voice_processing": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: old)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = Vault()
        let document = try SettingsDocument(url: root.appendingPathComponent("config.json"), mic: nil,
                                            environment: [:], vault: vault, sandboxed: true)
        let plan = try ConfigImport(data: data, into: document.initial, sandboxed: true, home: "/Users/someone")
        let shown = plan.items.map { "\($0.title) \($0.detail)" }.joined(separator: "\n")
        for secret in secrets { #expect(!shown.contains(secret), "\(secret)") }
        #expect(plan.items.map(\.id) == ["xai", "anthropic", "transcription", "summary", "recording", "sync",
                                         "recordings", "notes", "dictation", "hook"])
        #expect(plan.items.filter(\.imported).map(\.id) == ["xai", "transcription", "summary", "recording", "sync"])
        #expect(shown.contains("2 key terms") && shown.contains("~/Vault/Notes") && shown.contains("Sync stays off"))
        #expect(plan.recordings?.hasSuffix("/Meetings") == true && plan.notes == "/Users/someone/Vault/Notes")
        #expect(plan.values.recordings.isEmpty && plan.values.notes.isEmpty && !plan.values.dictate && !plan.values.sync)

        _ = try document.save(plan.values, currentMic: nil, idle: true) { _ in }
        let saved = try Data(contentsOf: document.file.url)
        for secret in [secrets[0], secrets[1], secrets[5]] {
            #expect(saved.range(of: Data(secret.utf8)) == nil, "\(secret)")
        }
        #expect(Set(vault.values) == [secrets[0], secrets[1]])
        let config = ConfigSnapshot(state: ConfigState(contentsOf: document.file.url))
        #expect(config.problem == nil && config.transcriptionLanguage == "fr" && config.summaryDestination == .anthropic)
        #expect(config.summaryModel == "custom-model" && config.micVoiceProcessing && config.onStop == nil)
        #expect(config.library(environment: [:], store: vault).destination == nil)
        #expect(config.apiKey("xai", environment: [:], store: vault) == secrets[0])
        #expect(config.folder("recordings_dir") == nil && !config.dictationEnabled)

        let local = try ConfigImport(data: data, into: document.initial, sandboxed: false, home: "/Users/someone")
        #expect(local.values.recordings == "~/Meetings" && local.values.dictate)
        #expect(local.items.first(where: { $0.id == "hook" })?.imported == false && local.values.hook == SecretEdit())
    }

    @Test func importLeavesBehindValuesSettingsWouldRefuse() throws {
        let current = try SettingsValues(json: [:], mic: nil)
        let terms = (1...101).map { "term \($0)" }
        let data = try JSONSerialization.data(withJSONObject: [
            "transcription": ["engine": "parakeet", "language": "English", "key_terms": terms],
            "summary": ["provider": "anthropic", "model": "has space"],
        ])
        let plan = try ConfigImport(data: data, into: current, sandboxed: true)
        #expect(plan.values.engine == "parakeet" && plan.values.provider == "anthropic")
        #expect(plan.values.language == current.language && plan.values.terms.isEmpty && plan.values.model.isEmpty)
        let skipped = try #require(plan.items.first(where: { $0.id == "skipped" }))
        #expect(!skipped.imported && skipped.detail.contains("language hint, key terms, summary model"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = try SettingsDocument(url: root.appendingPathComponent("config.json"), mic: nil,
                                            environment: [:], vault: EmptyStore(), sandboxed: true)
        _ = try document.save(plan.values, currentMic: nil, idle: true) { _ in }
        #expect(ConfigSnapshot(state: ConfigState(contentsOf: document.file.url)).transcriptionEngine == "parakeet")
    }

    @Test func importRefusesFilesThatAreNotUsableSettings() throws {
        let current = try SettingsValues(json: [:], mic: nil)
        func failure(_ text: String) -> ConfigImport.Failure? {
            do {
                _ = try ConfigImport(data: Data(text.utf8), into: current, sandboxed: true)
                return nil
            } catch {
                return error as? ConfigImport.Failure
            }
        }
        #expect(failure("") == .unreadable)
        #expect(failure("{") == .notSettings && failure("[]") == .notSettings)
        #expect(failure(#"{"name":"something else"}"#) == .notSettings)
        #expect(failure(#"{"summary":{"enabled":"yes"}}"#) == .value("summary.enabled"))
        #expect(ConfigImport.Failure.value("summary.enabled").message.contains("nothing was imported"))

        let placeholder = try ConfigImport(data: Data(#"{"api_keys":{"xai":"xai-REPLACE_WITH_YOUR_KEY","anthropic":"has space"}}"#.utf8),
                                           into: current, sandboxed: true)
        #expect(placeholder.values == current && !placeholder.importsAnything)
        #expect(placeholder.items.map(\.id) == ["anthropic"])
    }

    @Test func existingRecordingsAreCountedByNameOnly() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        #expect(ExistingRecordings.count(in: root) == 0)
        for (folder, meta) in [("2026-01-05-0900-standup", true), ("2026-01-06-1400", true), ("scratch", false), (".hidden", true)] {
            let dir = root.appendingPathComponent(folder)
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
            if meta { try Data("not even json".utf8).write(to: dir.appendingPathComponent("meta.json")) }
        }
        #expect(ExistingRecordings.count(in: root) == 2)
        #expect(ExistingRecordings.count(in: root, limit: 1) <= 1)
        #expect(ExistingRecordings.promise(0).hasPrefix("Quilla only reads"))
        #expect(ExistingRecordings.promise(2).contains("2 earlier meetings") && ExistingRecordings.promise(1).contains("1 earlier meeting "))
        #expect(ExistingRecordings.promise(2).contains("never transcribes, summarizes, uploads, moves or changes"))
    }
}
