import Foundation
import Testing
@testable import quill

private func config(_ json: [String: Any]) -> ConfigSnapshot {
    ConfigSnapshot(state: .ready(json))
}

private func warning(_ check: Check?) -> String? {
    guard let check, case .warn(let message) = check.status else { return nil }
    return message
}

private func isOK(_ check: Check?) -> Bool {
    guard let check, case .ok = check.status else { return false }
    return true
}

@Suite struct DoctorTests {
    @Test func unreachableNotesFolderNeverBlocksRecording() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let blocker = root.appendingPathComponent("file")
        try Data().write(to: blocker)

        #expect(DoctorReport.checkNotes(nil) == nil)
        #expect(isOK(DoctorReport.checkNotes(root)))
        let creatable = root.appendingPathComponent("Vault/Meetings")
        #expect(isOK(DoctorReport.checkNotes(creatable)))
        #expect(!files.fileExists(atPath: root.appendingPathComponent("Vault").path))

        for unreachable in [blocker, blocker.appendingPathComponent("Meetings"),
                            URL(fileURLWithPath: "/dev/null/vault/Meetings")] {
            let check = try #require(DoctorReport.checkNotes(unreachable))
            #expect(warning(check)?.contains("summary copies are paused") == true)
            #expect(DoctorReport.allOK([check]))
            #expect(!DoctorReport.canUse(folder: unreachable))
        }
        if geteuid() != 0 {
            let locked = root.appendingPathComponent("locked")
            try files.createDirectory(at: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
            #expect(!DoctorReport.canUse(folder: locked))
            #expect(!DoctorReport.canUse(folder: locked.appendingPathComponent("Meetings")))
            #expect(DoctorReport.allOK([try #require(DoctorReport.checkNotes(locked))]))
        }
    }

    @Test func doctorDoesNotCallAPlaceholderOrAnUnusedProviderOK() {
        let keys: [String: String] = ["xai": "xai-REPLACE_WITH_YOUR_KEY", "anthropic": "synthetic"]
        let lookup: (String) -> String? = { keys[$0] }
        #expect(DoctorReport.keyProblem(nil) == "no API key" && DoctorReport.keyProblem("") == "no API key")
        #expect(DoctorReport.keyProblem("synthetic") == nil)

        #expect(warning(DoctorReport.checkTranscription(config([:]), key: lookup))?.contains("example placeholder") == true)
        #expect(warning(DoctorReport.checkTranscription(config([:]), key: { _ in nil }))?.contains("no API key") == true)
        #expect(isOK(DoctorReport.checkTranscription(config([:]), key: { _ in "synthetic" })))
        #expect(warning(DoctorReport.checkTranscription(config(["transcription": ["enabled": false]]), key: lookup))
            == "disabled in config")

        #expect(warning(DoctorReport.checkSummary(config([:]), key: lookup))?.contains("example placeholder") == true)
        #expect(isOK(DoctorReport.checkSummary(config(["summary": ["provider": "anthropic"]]), key: lookup)))
        #expect(warning(DoctorReport.checkSummary(config(["summary": ["provider": "openai"]]), key: { _ in "synthetic" }))?
            .contains("unsupported provider \"openai\"") == true)
        #expect(warning(DoctorReport.checkSummary(config(["transcription": ["enabled": false]]), key: { _ in "synthetic" }))
            == "off while transcription is disabled")
        #expect(warning(DoctorReport.checkSummary(config(["summary": ["enabled": false]]), key: { _ in "synthetic" }))
            == "disabled in config")

        let broken = ConfigSnapshot(state: .broken(.syntax))
        #expect(warning(DoctorReport.checkTranscription(broken, key: { _ in "synthetic" }))?.contains("repaired") == true)
        #expect(warning(DoctorReport.checkSummary(broken, key: { _ in "synthetic" }))?.contains("repaired") == true)
        for check in [DoctorReport.checkTranscription(broken, key: lookup), DoctorReport.checkSummary(broken, key: lookup)] {
            #expect(check.remediation?.contains("api_keys") != true)
        }
    }

    @Test func plainTextKeysReadableByOthersAreReported() throws {
        let files = FileManager.default
        let url = files.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? files.removeItem(at: url) }
        try Data("{}".utf8).write(to: url)
        let plain = config(["api_keys": ["xai": "synthetic"]])
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(warning(DoctorReport.checkKeyStorage(plain, file: url))?.contains("plain text") == true)
        #expect(DoctorReport.checkKeyStorage(config(["mac_keychain": ["xai": UUID().uuidString]]), file: url) == nil)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(DoctorReport.checkKeyStorage(plain, file: url) == nil)
        #expect(DoctorReport.checkKeyStorage(ConfigSnapshot(state: .missing), file: url) == nil)
    }

    @Test func settingsSaysWhenTheFileIsALink() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let real = root.appendingPathComponent("dotfiles.json")
        try Data(#"{"meeting_detect":false}"#.utf8).write(to: real)
        let link = root.appendingPathComponent("config.json")
        try files.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: SettingsError.link) { _ = try SettingsFile(url: link) }
        #expect(ConfigSnapshot(state: ConfigState(contentsOf: link)).meetingDetect == false)
        try files.removeItem(at: link)
        try files.linkItem(at: real, to: link)
        #expect(throws: SettingsError.link) { _ = try SettingsFile(url: link) }
        #expect(SettingsError.link.rawValue.contains("link"))
        #expect(try Data(contentsOf: real) == Data(#"{"meeting_detect":false}"#.utf8))
    }
}
