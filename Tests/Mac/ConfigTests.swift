import Foundation
import Testing
@testable import quill

private struct FixedStore: CredentialStore {
    func read(_ id: UUID, for name: String) -> String? { "stored-\(name)" }
    func add(_ value: String, id: UUID, for name: String) throws {}
    func remove(_ id: UUID, for name: String) throws {}
}

private final class ConfigFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var url: URL { root.appendingPathComponent("config.json") }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var snapshot: ConfigSnapshot { ConfigSnapshot(state: ConfigState(contentsOf: url)) }

    func snapshot(_ text: String?) throws -> ConfigSnapshot {
        try? FileManager.default.removeItem(at: url)
        if let text { try Data(text.utf8).write(to: url) }
        return snapshot
    }
}

@Suite struct ConfigTests {
    private let environment = ["XAI_API_KEY": "synthetic-x", "ANTHROPIC_API_KEY": "synthetic-a",
                               "OPENAI_API_KEY": "synthetic-o", "QUILL_LIBRARY_TOKEN": "synthetic-token"]
    private let everythingOn = #""transcription":{"enabled":true,"engine":"xai"},"summary":{"enabled":true},"#
        + #""dictation":{"enabled":true},"on_stop":"hook","notes_dir":"/Notes","recordings_dir":"/Meetings","#
        + #""api_keys":{"xai":"file-x","anthropic":"file-a"},"#
        + #""library":{"enabled":true,"base_url":"https://library.invalid","device_token":"file-token"}"#

    @Test func fileThatCannotBeUsedTurnsProcessingOff() throws {
        let fixture = try ConfigFixture()
        let cases: [(String, ConfigProblem)] = [
            ("", .syntax), ("{", .syntax), ("[]", .syntax), (#""text""#, .syntax),
            ("{\(everythingOn)", .syntax),
            (#"{"transcription":{"enabled":"false"}}"#, .value("transcription.enabled")),
            (#"{"transcription":{"engine":7}}"#, .value("transcription.engine")),
            (#"{"transcription":{"key_terms":"Quilla"}}"#, .value("transcription.key_terms")),
            (#"{"summary":false}"#, .value("summary")),
            (#"{"summary":{"enabled":0}}"#, .value("summary.enabled")),
            (#"{"library":{"enabled":1,"base_url":"https://library.invalid"}}"#, .value("library.enabled")),
            (#"{"api_keys":{"xai":["key"]}}"#, .value("api_keys.xai")),
            (#"{"on_stop":["hook"]}"#, .value("on_stop")),
            (#"{"mac_keychain":{"xai":"not-a-uuid"}}"#, .value("mac_keychain.xai")),
            ("{\(everythingOn),\"meeting_detect\":\"yes\"}", .value("meeting_detect")),
        ]
        for (text, problem) in cases {
            let config = try fixture.snapshot(text)
            #expect(config.problem == problem, "\(text)")
            #expect(!config.transcriptionEnabled && !config.summaryEnabled && !config.dictationEnabled, "\(text)")
            #expect(config.summaryDestination == .disabled)
            #expect(config.onStop == nil && config.folder("notes_dir") == nil)
            #expect(config.folder("recordings_dir")?.path == (text.contains("meeting_detect") ? "/Meetings" : nil))
            for provider in ["xai", "XAI", "anthropic", "openai"] {
                #expect(config.apiKey(provider, environment: environment, store: FixedStore()) == nil, "\(text)")
            }
            #expect(config.library(environment: environment, store: FixedStore()).destination == nil)
        }
        let repaired = try fixture.snapshot("{\(everythingOn)}")
        #expect(repaired.problem == nil && repaired.transcriptionEnabled && repaired.dictationEnabled)
        #expect(repaired.summaryDestination == .xai && repaired.onStop == "hook")
        #expect(repaired.apiKey("anthropic", environment: [:], store: FixedStore()) == "file-a")
        #expect(repaired.library(environment: [:], store: FixedStore()).destination?.host == "library.invalid")
    }

    @Test func nullMeansUnsetAsItAlwaysDid() throws {
        let fixture = try ConfigFixture()
        let config = try fixture.snapshot("""
            {"recordings_dir":null,"notes_dir":null,"on_stop":null,"meeting_detect":null,"mic_voice_processing":null,
             "transcription":{"engine":"parakeet","enabled":null,"language":null,"streaming":null,"key_terms":null},
             "summary":{"enabled":null,"provider":null,"model":null,"prompt":null},"dictation":null,"library":null,
             "api_keys":{"xai":null,"anthropic":null},"mac_keychain":{"xai":null},"mac_bookmarks":null}
            """)
        #expect(config.problem == nil)
        #expect(config.transcriptionEnabled && config.transcriptionEngine == "parakeet" && config.transcriptionLanguage == "en")
        #expect(config.summaryDestination == .xai && config.summaryModel == nil && config.meetingDetect)
        #expect(config.folder("recordings_dir") == nil && config.folder("notes_dir") == nil && config.onStop == nil)
        #expect(config.apiKey("xai", environment: environment, store: FixedStore()) == "synthetic-x")
        #expect(config.apiKey("xai", environment: [:], store: FixedStore()) == nil)
        for key in ["recordings_dir", "notes_dir", "on_stop", "meeting_detect", "mic_voice_processing", "transcription",
                    "summary", "library", "dictation", "api_keys", "mac_keychain", "mac_bookmarks"] {
            #expect(try fixture.snapshot("{\"\(key)\":null,\"transcription\":{\"engine\":\"parakeet\"}}").problem == nil
                    || key == "transcription", "\(key)")
            #expect(try fixture.snapshot("{\"\(key)\":null}").problem == nil, "\(key)")
        }
        let document = try SettingsDocument(url: fixture.url, mic: nil, environment: [:], vault: FixedStore(), sandboxed: false)
        var draft = document.initial
        #expect(draft.engine == "xai" && !draft.dictate)
        draft.voice = true
        _ = try document.save(draft, currentMic: nil, idle: true) { _ in }
        #expect(fixture.snapshot.problem == nil && fixture.snapshot.micVoiceProcessing)
    }

    @Test func aTypoElsewhereKeepsTheRecordingsFolderAndTheNoticeSaysWhereRecordingsGo() throws {
        let fixture = try ConfigFixture()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let bookmark = Data("bookmark".utf8).base64EncodedString()
        let typo = try fixture.snapshot("""
            {"recordings_dir":"/Volumes/Work/Meetings","notes_dir":"/Volumes/Work/Notes",
             "mac_bookmarks":{"recordings_dir":"\(bookmark)","notes_dir":"\(bookmark)"},
             "transcription":{"enabled":"false"}}
            """)
        #expect(typo.problem == .value("transcription.enabled") && !typo.transcriptionEnabled)
        #expect(typo.folder("recordings_dir")?.path == "/Volumes/Work/Meetings" && typo.folder("notes_dir") == nil)
        let access = FolderAccess(json: typo.folderSettings) { data, _ in
            URL(fileURLWithPath: "/resolved/" + String(decoding: data, as: UTF8.self))
        }
        #expect(access.recordings?.path == "/resolved/bookmark" && access.notes == nil && !access.failed)
        let notice = try #require(typo.problem?.notice(recordings: URL(fileURLWithPath: "/Volumes/Work/Meetings")))
        #expect(notice.contains("new recordings are kept in /Volumes/Work/Meetings"))
        #expect(notice.contains("transcription.enabled") && notice.contains("not transcribed, summarized or synced"))

        for text in [#"{"recordings_dir":7,"summary":false}"#, #"{"recordings_dir":"/Volumes/Work/Meetings","#] {
            let config = try fixture.snapshot(text)
            #expect(config.problem != nil && config.folder("recordings_dir") == nil && config.folderSettings.isEmpty)
        }
        #expect(ConfigProblem.syntax.notice(recordings: home.appendingPathComponent("Recordings"))
            .contains("new recordings are kept in ~/Recordings"))
        #expect(ConfigProblem.unreadable.notice(recordings: home).contains("kept in ~ and"))
    }

    @Test func missingFileKeepsDocumentedDefaults() throws {
        let config = try ConfigFixture().snapshot(nil)
        #expect(config.problem == nil)
        #expect(config.transcriptionEnabled && config.transcriptionEngine == "xai" && config.transcriptionStreaming)
        #expect(config.transcriptionLanguage == "en" && config.transcriptionKeyTerms.isEmpty)
        #expect(config.summaryEnabled && config.summaryDestination == .xai && config.summaryModel == nil)
        #expect(config.meetingDetect && !config.micVoiceProcessing && !config.dictationEnabled)
        #expect(config.onStop == nil && config.folder("recordings_dir") == nil && config.folder("notes_dir") == nil)
        #expect(config.apiKey("xai", environment: environment, store: FixedStore()) == "synthetic-x")
        #expect(config.apiKey("xai", environment: [:], store: FixedStore()) == nil)
        #expect(config.library(environment: environment, store: FixedStore()).destination == nil)
    }

    @Test func usableFileIsReadAsWritten() throws {
        let id = UUID().uuidString
        let config = try ConfigFixture().snapshot("""
            {"recordings_dir":"/Volumes/Meetings","notes_dir":"","meeting_detect":false,"mic_voice_processing":true,
             "transcription":{"enabled":false,"engine":"parakeet","language":"fr","streaming":false,"key_terms":["Quilla"]},
             "summary":{"provider":"anthropic","model":"custom","prompt":"  "},"dictation":{"enabled":true,"hotkey":"f5"},
             "on_stop":"hook","api_keys":{"openai":"file-o"},"mac_keychain":{"xai":"\(id)","later":7},
             "future":{"anything":[1,2]},"library":{"unknown":1}}
            """)
        #expect(config.problem == nil)
        #expect(config.folder("recordings_dir")?.path == "/Volumes/Meetings" && config.folder("notes_dir") == nil)
        #expect(!config.meetingDetect && config.micVoiceProcessing)
        #expect(!config.transcriptionEnabled && config.transcriptionEngine == "parakeet" && !config.transcriptionStreaming)
        #expect(config.transcriptionLanguage == "fr" && config.transcriptionKeyTerms == ["Quilla"])
        #expect(config.summaryDestination == .anthropic && config.summaryModel == "custom" && config.summaryPrompt == nil)
        #expect(config.dictationEnabled && config.dictationHotkey == "f5" && config.onStop == "hook")
        #expect(config.apiKey("xai", environment: [:], store: FixedStore()) == "stored-xai")
        #expect(config.apiKey("xai", environment: environment, store: FixedStore()) == "synthetic-x")
        #expect(config.apiKey("openai", environment: [:], store: FixedStore()) == "file-o")
        #expect(config.apiKey("anthropic", environment: [:], store: FixedStore()) == nil)
    }

    @Test func unreadableFilesAreNotMissingFiles() throws {
        let fixture = try ConfigFixture()
        let files = FileManager.default
        try files.createSymbolicLink(at: fixture.url, withDestinationURL: fixture.root.appendingPathComponent("gone"))
        #expect(fixture.snapshot.problem == .unreadable)
        try files.removeItem(at: fixture.url)
        try files.createDirectory(at: fixture.url, withIntermediateDirectories: false)
        #expect(fixture.snapshot.problem == .unreadable)
        try files.removeItem(at: fixture.url)
        let real = fixture.root.appendingPathComponent("real.json")
        try Data(#"{"transcription":{"enabled":false}}"#.utf8).write(to: real)
        try files.createSymbolicLink(at: fixture.url, withDestinationURL: real)
        #expect(fixture.snapshot.problem == nil && !fixture.snapshot.transcriptionEnabled)
        if geteuid() != 0 {
            try files.setAttributes([.posixPermissions: 0], ofItemAtPath: real.path)
            #expect(fixture.snapshot.problem == .unreadable)
            #expect(fixture.snapshot.apiKey("xai", environment: environment, store: FixedStore()) == nil)
        }
    }

    @Test func startingFreshKeepsTheOldFileUnchanged() throws {
        let fixture = try ConfigFixture()
        let broken = Data("{ not json".utf8)
        try broken.write(to: fixture.url)
        #expect(throws: SettingsError.malformed) { _ = try SettingsFile(url: fixture.url) }
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try SettingsFile.setAside(fixture.url, now: moment)
        #expect(first.lastPathComponent.hasPrefix("config.unusable-") && first.pathExtension == "json")
        #expect(first.deletingLastPathComponent().path == fixture.url.deletingLastPathComponent().path)
        #expect(try Data(contentsOf: first) == broken)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        #expect(throws: SettingsError.file) { _ = try SettingsFile.setAside(fixture.url, now: moment) }
        let other = Data("[]".utf8)
        try other.write(to: fixture.url)
        let second = try SettingsFile.setAside(fixture.url, now: moment)
        #expect(second != first)
        #expect(try Data(contentsOf: first) == broken)
        #expect(try Data(contentsOf: second) == other)
        #expect(fixture.snapshot.problem == nil)
        let fresh = try SettingsFile(url: fixture.url)
        #expect(fresh.original == nil)
        try fresh.write(["meeting_detect": false])
        #expect(fixture.snapshot.problem == nil && !fixture.snapshot.meetingDetect)
        #expect(try Data(contentsOf: first) == broken)
    }

    @Test func aCopiedDirectoryDescriptorDoesNotBlockTheNextSettingsSave() throws {
        let fixture = try ConfigFixture()
        for fail in [false, true] {
            var inherited: Int32 = -1
            defer { if inherited >= 0 { close(inherited) } }
            do {
                try SettingsFile.withDirectoryLock(at: fixture.root) { directory in
                    inherited = dup(directory)
                    try #require(inherited >= 0)
                    #expect(throws: SettingsError.conflict) {
                        try SettingsFile(url: fixture.url).write(["meeting_detect": true])
                    }
                    if fail { throw SettingsError.file }
                }
            } catch SettingsError.file where fail {}
            try SettingsFile(url: fixture.url).write(["meeting_detect": fail])
            #expect(fixture.snapshot.meetingDetect == fail)
        }
    }

    @Test func savingKeepsUnrelatedSettingsBackups() throws {
        let fixture = try ConfigFixture()
        let backup = fixture.root.appendingPathComponent(".settings-backup")
        let contents = Data("keep".utf8)
        try contents.write(to: backup)
        try SettingsFile(url: fixture.url).write(["meeting_detect": true])
        #expect(try Data(contentsOf: backup) == contents)
    }

    @Test func savingClearsTemporaryFilesFromInterruptedSaves() throws {
        let fixture = try ConfigFixture()
        let files = FileManager.default
        let stale = fixture.root.appendingPathComponent(".settings-\(UUID().uuidString)")
        let kept = fixture.root.appendingPathComponent("config.unusable-20260101-000000.json")
        try Data("{}".utf8).write(to: stale)
        try Data("kept".utf8).write(to: kept)
        try SettingsFile(url: fixture.url).write(["meeting_detect": true])
        #expect(try files.contentsOfDirectory(atPath: fixture.root.path).sorted() == [kept.lastPathComponent, "config.json"].sorted())
        #expect(try Data(contentsOf: kept) == Data("kept".utf8))
        #expect(try files.attributesOfItem(atPath: fixture.url.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func everyKeySettingsWritesPassesTheSchema() throws {
        let fixture = try ConfigFixture()
        let document = try SettingsDocument(url: fixture.url, mic: nil, environment: [:], vault: FixedStore(), sandboxed: false)
        var draft = document.initial
        draft.recordings = "~/Meetings"
        draft.notes = "/Volumes/Notes"
        draft.voice = true
        draft.detection = false
        draft.transcribe = false
        draft.engine = "parakeet"
        draft.language = "fr"
        draft.stream = false
        draft.terms = "Quilla\nPlume"
        draft.summarize = false
        draft.provider = "anthropic"
        draft.model = "custom"
        draft.prompt = "Decisions first."
        draft.sync = true
        draft.endpoint = "https://library.invalid"
        draft.dictate = true
        draft.hotkey = "f5"
        draft.hook.value = "hook"
        draft.credentials = [.xai: SecretEdit(value: "one"), .anthropic: SecretEdit(value: "two"),
                             .device_token: SecretEdit(value: "three")]
        _ = try document.save(draft, currentMic: nil, idle: true) { _ in }
        let config = fixture.snapshot
        #expect(config.problem == nil)
        #expect(!config.transcriptionEnabled && config.summaryDestination == .disabled && config.dictationEnabled)
        #expect(config.folder("notes_dir")?.path == "/Volumes/Notes" && config.onStop == "hook")
        #expect(config.library(environment: [:], store: FixedStore()).destination?.host == "library.invalid")
    }

    @Test func settingsNameWhatNeedsARestart() throws {
        let fixture = try ConfigFixture()
        for sandboxed in [false, true] {
            let document = try SettingsDocument(url: fixture.url, mic: nil, environment: [:], vault: FixedStore(),
                                                sandboxed: sandboxed)
            var draft = document.initial
            draft.voice = true
            draft.transcribe = false
            draft.provider = "anthropic"
            draft.sync = true
            draft.credentials[.xai] = SecretEdit(value: "synthetic")
            #expect(document.restartReasons(draft).isEmpty)
            draft.recordings = "/Volumes/Meetings"
            draft.notes = "/Volumes/Notes"
            draft.detection = false
            draft.dictate = true
            #expect(document.restartReasons(draft) == (sandboxed
                ? ["the recordings folder", "the folder for summary copies", "meeting detection"]
                : ["the recordings folder", "meeting detection", "dictation"]))
        }
    }

    @Test func restartNoticeReadsAsASentence() {
        #expect(SettingsDocument.restartNotice(["meeting detection"])
            == "Meeting detection takes effect the next time Quilla starts. Everything else is already in use.")
        #expect(SettingsDocument.restartNotice(["the recordings folder", "meeting detection", "dictation"])
            .hasPrefix("The recordings folder, meeting detection and dictation take effect"))
    }

    @Test func renewalPreservesChangedGrantsAndMalformedSettings() throws {
        let fixture = try ConfigFixture()
        let original: [String: Any] = ["recordings_dir": "/Original", "mac_bookmarks": ["recordings_dir": "YQ=="]]
        let access = FolderAccess(json: original) { _, outdated in
            outdated = true
            return fixture.root
        }
        for (key, value) in [("recordings_dir", "/Other" as Any),
                             ("mac_bookmarks", ["recordings_dir": "Yg=="] as Any),
                             ("meeting_detect", "invalid" as Any)] {
            var changed = original
            changed[key] = value
            let before = try JSONSerialization.data(withJSONObject: changed)
            try before.write(to: fixture.url)
            #expect(!SettingsFile.renewStaleBookmarks(at: fixture.url, folders: access) { _ in "Yw==" })
            #expect(try Data(contentsOf: fixture.url) == before)
        }
    }

    @Test func staleFolderBookmarksAreRenewedWithoutAskingAgain() throws {
        let fixture = try ConfigFixture()
        let recordings = fixture.root.appendingPathComponent("Meetings")
        let json: [String: Any] = ["recordings_dir": "/Old/Meetings", "notes_dir": "/Old/Notes", "meeting_detect": false,
                                   "mac_bookmarks": ["recordings_dir": Data("old-r".utf8).base64EncodedString(),
                                                     "notes_dir": Data("old-n".utf8).base64EncodedString()]]
        try JSONSerialization.data(withJSONObject: json).write(to: fixture.url)
        func access(stale: Bool, notes: Bool = true) -> FolderAccess {
            FolderAccess(json: fixture.snapshot.json ?? [:]) { data, outdated in
                if data == Data("old-n".utf8) && !notes { throw SettingsError.bookmark }
                outdated = stale && data == Data("old-r".utf8)
                return data == Data("old-n".utf8) ? fixture.root.appendingPathComponent("Notes") : recordings
            }
        }
        let fresh: (URL) throws -> String = { Data("new-\($0.lastPathComponent)".utf8).base64EncodedString() }
        let before = try Data(contentsOf: fixture.url)
        #expect(!SettingsFile.renewStaleBookmarks(at: fixture.url, folders: access(stale: false), bookmark: fresh))
        #expect(try Data(contentsOf: fixture.url) == before)
        #expect(!SettingsFile.renewStaleBookmarks(at: fixture.url, folders: access(stale: true)) { _ in throw SettingsError.bookmark })
        #expect(!SettingsFile.renewStaleBookmarks(at: fixture.url, folders: access(stale: true)) { folder in
            guard folder == recordings else { throw SettingsError.bookmark }
            return try fresh(folder)
        })
        #expect(try Data(contentsOf: fixture.url) == before)
        #expect(access(stale: true).guidance == nil)

        #expect(SettingsFile.renewStaleBookmarks(at: fixture.url, folders: access(stale: true, notes: false), bookmark: fresh))
        var saved = try #require(fixture.snapshot.json?["mac_bookmarks"] as? [String: String])
        #expect(saved == ["recordings_dir": Data("new-Meetings".utf8).base64EncodedString(),
                          "notes_dir": Data("old-n".utf8).base64EncodedString()])
        #expect(fixture.snapshot.problem == nil && fixture.snapshot.folder("recordings_dir")?.path == "/Old/Meetings")
        #expect(!fixture.snapshot.meetingDetect)

        try JSONSerialization.data(withJSONObject: json).write(to: fixture.url)
        #expect(SettingsFile.renewStaleBookmarks(at: fixture.url, folders: access(stale: true), bookmark: fresh))
        saved = try #require(fixture.snapshot.json?["mac_bookmarks"] as? [String: String])
        #expect(saved["notes_dir"] == Data("new-Notes".utf8).base64EncodedString())
    }
}
