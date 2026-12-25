import Foundation
import Testing
@testable import quill

private struct SecretStore: CredentialStore {
    var value: String? = "keychain-secret-value"
    func read(_ id: UUID, for name: String) -> String? { value }
    func add(_ value: String, id: UUID, for name: String) throws {}
    func remove(_ id: UUID, for name: String) throws {}
}

private func snapshot(_ json: [String: Any]) -> ConfigSnapshot {
    ConfigSnapshot(state: .ready(json))
}

private func row(_ id: String, in diagnostics: Diagnostics) -> Diagnostics.Row? {
    diagnostics.sections.flatMap(\.rows).first(where: { $0.id == id })
}

@Suite struct DiagnosticsTests {
    @Test func displaySurfacesFixesFirstWithoutDuplicatingRows() throws {
        var facts = DiagnosticFacts()
        facts.microphone = .denied
        facts.recordings = .init(path: "/Recordings", usable: false)
        let diagnostics = Diagnostics(facts)
        let first = try #require(diagnostics.displaySections.first)
        #expect(first.id == "attention" && first.rows.count == diagnostics.needsAttention)
        #expect(first.rows.allSatisfy { $0.level == .attention })
        #expect(diagnostics.displaySections.flatMap(\.rows).map(\.id).sorted() == diagnostics.sections.flatMap(\.rows).map(\.id).sorted())
        #expect(diagnostics.displaySections.allSatisfy { !$0.rows.isEmpty })
    }

    @Test func reportHoldsNoSecretsAddressesOrContent() {
        let secrets = ["file-secret-xai", "file-secret-token", "environment-secret", "keychain-secret-value",
                       "library.private.example", "secret-hook --flag", "Prompt with private names",
                       "Codename Heron", "someone", "SECRETCLIENT", "custom-private-model"]
        let json: [String: Any] = [
            "recordings_dir": "/Users/someone/SECRETCLIENT-Meetings", "notes_dir": "/Volumes/SECRETCLIENT/Notes",
            "on_stop": secrets[5],
            "api_keys": ["xai": secrets[0]], "mac_keychain": ["anthropic": UUID().uuidString],
            "transcription": ["key_terms": [secrets[7]]],
            "summary": ["provider": "anthropic", "prompt": secrets[6], "model": secrets[10]],
            "library": ["enabled": true, "base_url": "https://\(secrets[4])", "device_token": secrets[1]],
            "dictation": ["enabled": true],
        ]
        var facts = DiagnosticFacts()
        facts.home = "/Users/someone"
        facts.version = "1.0"
        facts.build = "42"
        facts.system = "macOS 15.5"
        facts.microphone = .denied
        facts.notifications = .denied
        facts.defaultRecordings = "/Users/someone/Recordings"
        facts.recordings = .init(path: "/Users/someone/SECRETCLIENT-Meetings", usable: true)
        facts.notes = .init(path: "/Volumes/SECRETCLIENT/Notes", usable: false)
        facts.storage = .init(meetings: 12, bytes: 3_500_000_000)
        facts.syncStatus = "library: 3 synced, 1 pending"
        facts.read(snapshot(json), environment: ["ANTHROPIC_API_KEY": secrets[2]], store: SecretStore())
        let diagnostics = Diagnostics(facts)
        let report = diagnostics.report(at: Date(timeIntervalSince1970: 1_800_000_000))
        for secret in secrets {
            #expect(!report.contains(secret), "\(secret)")
        }
        #expect(report.contains("Quilla 1.0 (42) · Local build · macOS 15.5"))
        #expect(report.contains("Recordings folder: A folder you chose."))
        #expect(report.contains("Summary copies: Quilla can’t write to a folder you chose on another volume."))
        #expect(row("recordings", in: diagnostics)?.detail == "~/SECRETCLIENT-Meetings.")
        #expect(row("notes", in: diagnostics)?.detail.contains("/Volumes/SECRETCLIENT/Notes") == true)
        #expect(row("summaries", in: diagnostics)?.detail.contains("custom-private-model") == true)
        facts.recordings.path = facts.defaultRecordings
        facts.rootOverride = true
        #expect(Diagnostics(facts).report().contains("Recordings folder: The default folder (set by --out for this launch)."))
        #expect(report.contains("12 meetings") && report.contains("3 synced, 1 pending"))
        #expect(report.contains("[!!] Microphone") && report.contains("[ok] Summaries: Anthropic, a model you chose, key from the environment."))
        #expect(row("plaintext", in: diagnostics)?.fix == .pane("API Keys"))
        #expect(row("input-monitoring", in: diagnostics)?.fix == .privacy("Privacy_ListenEvent"))
        #expect(row("notes", in: diagnostics)?.level == .attention)
        #expect(diagnostics.needsAttention == 4)
    }

    @Test func missingKeysAndBrokenSettingsAreExplained() {
        var facts = DiagnosticFacts()
        facts.sandboxed = true
        facts.recordings = .init(path: "/Recordings", usable: true)
        facts.read(ConfigSnapshot(state: .missing), environment: [:], store: SecretStore())
        var diagnostics = Diagnostics(facts)
        #expect(diagnostics.headline == "Quilla · App Store sandbox build")
        #expect(row("settings", in: diagnostics)?.level == .info)
        #expect(row("transcription", in: diagnostics)?.fix == .pane("API Keys"))
        #expect(row("summaries", in: diagnostics)?.level == .attention)
        #expect(row("sync", in: diagnostics)?.detail == "Off.")
        #expect(row("storage", in: diagnostics)?.detail == "Measuring…")
        #expect(row("microphone", in: diagnostics) == nil && row("input-monitoring", in: diagnostics) == nil)

        let id = UUID().uuidString
        facts.read(snapshot(["mac_keychain": ["xai": id], "dictation": ["enabled": true]]), environment: [:],
                   store: SecretStore(value: nil))
        diagnostics = Diagnostics(facts)
        #expect(row("transcription", in: diagnostics)?.detail.contains("can’t be read from Keychain") == true)
        #expect(row("input-monitoring", in: diagnostics) == nil)

        facts.read(snapshot(["api_keys": ["xai": "xai-REPLACE_WITH_YOUR_KEY"]]), environment: [:], store: SecretStore())
        diagnostics = Diagnostics(facts)
        #expect(row("transcription", in: diagnostics)?.detail.contains("placeholder") == true)
        #expect(row("summaries", in: diagnostics)?.level == .attention)

        facts.read(snapshot(["transcription": ["engine": "parakeet"], "summary": ["enabled": false],
                             "library": ["enabled": true]]), environment: [:], store: SecretStore())
        facts.modelReady = false
        diagnostics = Diagnostics(facts)
        #expect(row("transcription", in: diagnostics)?.level == .info)
        #expect(row("summaries", in: diagnostics)?.detail == "Off.")
        #expect(row("sync", in: diagnostics)?.fix == .pane("Library Sync"))

        facts.read(ConfigSnapshot(state: .broken(.value("summary.enabled"))),
                   environment: ["XAI_API_KEY": "environment-secret"], store: SecretStore())
        diagnostics = Diagnostics(facts)
        #expect(row("settings", in: diagnostics)?.level == .attention)
        #expect(row("settings", in: diagnostics)?.detail.contains("summary.enabled") == true)
        #expect(row("transcription", in: diagnostics)?.detail == "Off until the settings file is repaired.")
        #expect(row("summaries", in: diagnostics) == nil && row("sync", in: diagnostics) == nil)

        #expect(row("other-recorder", in: diagnostics) == nil)
        facts.otherRecorder = true
        #expect(row("other-recorder", in: Diagnostics(facts))?.level == .attention)

        facts.recordings.usable = false
        facts.folderGuidance = "Read-only. Choose the recordings folder again in Settings → Recording, then restart Quilla."
        diagnostics = Diagnostics(facts)
        #expect(row("recordings", in: diagnostics)?.detail == facts.folderGuidance)
        #expect(row("storage", in: diagnostics) == nil)
    }

    @Test func unavailableAndPartialStorageAreNotReportedAsEmpty() {
        var facts = DiagnosticFacts()
        facts.recordings = .init(path: "/Recordings", usable: true)
        facts.storageUnavailable = true
        #expect(row("storage", in: Diagnostics(facts))?.detail.contains("Couldn’t measure") == true)
        facts.storageUnavailable = false
        facts.storage = .init(meetings: 1, bytes: 100, incomplete: true)
        #expect(row("storage", in: Diagnostics(facts))?.detail.contains("Some files couldn’t be counted") == true)
    }

    @Test func onlyRegularTopLevelMetadataCountsAsAMeeting() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder")
        let nested = folder.appendingPathComponent("nested")
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        let marker = nested.appendingPathComponent("meta.json")
        try Data(count: 42).write(to: marker)
        try files.createSymbolicLink(at: folder.appendingPathComponent("meta.json"), withDestinationURL: marker)
        try files.createDirectory(at: root.appendingPathComponent("other/meta.json"), withIntermediateDirectories: true)
        #expect(StorageUsage.measure(root) == .init(meetings: 0, bytes: 42))
    }

    @Test func storageCountsMeetingFoldersWithoutOpeningThem() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        #expect(StorageUsage.measure(root) == nil)
        for (folder, sizes) in [("2026-01-05-0900-standup", [1000, 24]), ("2026-01-06-1400", [500]), (".hidden", [9000]),
                                ("not-a-meeting", [300])] {
            let dir = root.appendingPathComponent(folder).appendingPathComponent("nested")
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
            if folder.hasPrefix("2026") {
                try Data(count: 10).write(to: dir.deletingLastPathComponent().appendingPathComponent("meta.json"))
            }
            for (index, size) in sizes.enumerated() {
                try Data(count: size).write(to: (index == 0 ? dir : dir.deletingLastPathComponent())
                    .appendingPathComponent("file-\(index).caf"))
            }
        }
        try Data(count: 70_000).write(to: root.appendingPathComponent("loose-file.txt"))
        try files.createSymbolicLink(at: root.appendingPathComponent("linked"),
                                     withDestinationURL: root.appendingPathComponent("2026-01-06-1400"))
        #expect(StorageUsage.measure(root) == DiagnosticFacts.Storage(meetings: 2, bytes: 1844))
    }
}
