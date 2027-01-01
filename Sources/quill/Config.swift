import Foundation
import CoreFoundation

enum SummaryDestination: String, Sendable {
    case disabled, xai, anthropic
}

struct LibraryConnection: Equatable, Sendable {
    let baseURL: URL
    let token: String

    init?(_ settings: [String: Any]?, tokenOverride: String?) {
        guard let raw = settings?["base_url"] as? String,
              let url = LibraryConfig.validURL(raw),
              let token = tokenOverride ?? settings?["device_token"] as? String,
              Credential.device_token.accepts(token),
              !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        self.baseURL = url
        self.token = token
    }
}

enum LibraryConfig: Sendable {
    case disabled
    case invalid
    case enabled(baseURL: URL, token: String)

    init(_ settings: [String: Any]?, tokenOverride: String?) {
        self.init(settings) { LibraryConnection(settings, tokenOverride: tokenOverride) }
    }

    fileprivate init(_ settings: [String: Any]?, connection: () -> LibraryConnection?) {
        guard let settings, let flag = settings["enabled"] as? NSNumber,
              CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else {
            self = .disabled
            return
        }
        guard let connection = connection() else {
            self = .invalid
            return
        }
        self = .enabled(baseURL: connection.baseURL, token: connection.token)
    }

    static func validURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { return nil }
        return url
    }

    var destination: URL? {
        if case .enabled(let baseURL, _) = self { return baseURL }
        return nil
    }
}

/// Why the settings file can't be used. While one of these holds, nothing is
/// transcribed, summarized, synced or dictated and no stop command runs:
/// a file Quilla can't trust must never fall back to cloud defaults.
enum ConfigProblem: Equatable, Sendable {
    case unreadable
    case syntax
    case value(String)

    var explanation: String {
        switch self {
        case .unreadable: "Quilla can’t read its settings file."
        case .syntax: "Quilla’s settings file isn’t valid JSON."
        case .value(let key): "Quilla’s settings file has an unexpected value for “\(key)”."
        }
    }

    /// The standing explanation for the library: what is wrong, where new
    /// recordings go meanwhile, and where to repair it.
    func notice(recordings: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = recordings.path
        let folder = path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        return "\(explanation) Until it’s repaired in Settings (⌘,), new recordings are kept in \(folder) "
            + "and are not transcribed, summarized or synced."
    }
}

enum ConfigState {
    case missing
    case ready([String: Any])
    /// `salvage` holds the recordings folder (and its sandbox bookmark) when
    /// the file parsed and that entry itself is sound, so a typo elsewhere
    /// does not also move new recordings to another folder.
    case broken(ConfigProblem, salvage: [String: Any] = [:])

    init(contentsOf url: URL) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A link that points nowhere is a file that exists and can't be used.
            let dangling = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
            self = dangling ? .broken(.unreadable) : .missing
            return
        } catch {
            self = .broken(.unreadable)
            return
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            self = .broken(.syntax)
            return
        }
        if let key = ConfigSchema.invalidKey(in: json) {
            var salvage: [String: Any] = [:]
            if let folder = json["recordings_dir"] as? String {
                salvage["recordings_dir"] = folder
                if let bookmark = (json["mac_bookmarks"] as? [String: Any])?["recordings_dir"] as? String {
                    salvage["mac_bookmarks"] = ["recordings_dir": bookmark]
                }
            }
            self = .broken(.value(key), salvage: salvage)
        } else {
            self = .ready(json)
        }
    }
}

/// The JSON types of every key Quilla reads. Unknown keys are left alone.
enum ConfigSchema {
    private enum Kind { case string, bool, strings }

    private static let groups = ["transcription", "summary", "library", "dictation", "api_keys",
                                 "mac_keychain", "mac_bookmarks"]
    private static let keys: [(group: String?, key: String, kind: Kind)] = [
        (nil, "recordings_dir", .string), (nil, "notes_dir", .string), (nil, "on_stop", .string),
        (nil, "mic_voice_processing", .bool), (nil, "meeting_detect", .bool),
        ("transcription", "enabled", .bool), ("transcription", "engine", .string),
        ("transcription", "language", .string), ("transcription", "streaming", .bool),
        ("transcription", "key_terms", .strings),
        ("summary", "enabled", .bool), ("summary", "provider", .string),
        ("summary", "model", .string), ("summary", "prompt", .string),
        ("library", "enabled", .bool), ("library", "base_url", .string), ("library", "device_token", .string),
        ("dictation", "enabled", .bool), ("dictation", "hotkey", .string),
        ("api_keys", "xai", .string), ("api_keys", "anthropic", .string),
    ]

    static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// The first known key whose value has the wrong type, as a dotted path
    /// such as `summary.enabled`, or nil when the document can be trusted.
    ///
    /// A JSON `null` is the same as leaving the key out: hand-edited files
    /// use it to mean "unset", and Quilla has always read it that way.
    static func invalidKey(in json: [String: Any]) -> String? {
        for group in groups {
            if let value = json[group], !(value is NSNull), !(value is [String: Any]) { return group }
        }
        for (group, key, kind) in keys {
            let container = group.map { json[$0] as? [String: Any] ?? [:] } ?? json
            guard let value = container[key], !(value is NSNull) else { continue }
            let valid = switch kind {
            case .string: value is String
            case .bool: isBool(value)
            case .strings: value is [String]
            }
            if !valid { return group.map { "\($0).\(key)" } ?? key }
        }
        for (key, value) in (json["mac_keychain"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key })
        where Credential(rawValue: key) != nil && !(value is NSNull)
            && (value as? String).flatMap(UUID.init(uuidString:)) == nil {
            return "mac_keychain.\(key)"
        }
        return nil
    }
}

/// The settings file as read at one moment. Everything that can send audio or
/// text off this Mac is decided here, so a file that can't be used turns all
/// of it off together. A missing file keeps the documented defaults.
struct ConfigSnapshot {
    let state: ConfigState

    var problem: ConfigProblem? {
        if case .broken(let problem, _) = state { return problem }
        return nil
    }

    /// The settings to read: empty when there is no file, nil when the file
    /// can't be used.
    var json: [String: Any]? {
        switch state {
        case .missing: [:]
        case .ready(let json): json
        case .broken: nil
        }
    }

    private func group(_ name: String) -> [String: Any]? {
        json?[name] as? [String: Any]
    }

    private func text(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    /// Where folders are read from: the settings, or what could be salvaged
    /// of them. A file that can't be used keeps its recordings folder when
    /// that entry is sound, and never its notes folder.
    var folderSettings: [String: Any] {
        switch state {
        case .missing: [:]
        case .ready(let json): json
        case .broken(_, let salvage): salvage
        }
    }

    func folder(_ key: String) -> URL? {
        guard let path = text(folderSettings[key]) else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    var onStop: String? { text(json?["on_stop"]) }
    var meetingDetect: Bool { json?["meeting_detect"] as? Bool ?? true }
    var micVoiceProcessing: Bool { json?["mic_voice_processing"] as? Bool ?? false }

    var transcriptionEnabled: Bool {
        guard json != nil else { return false }
        return group("transcription")?["enabled"] as? Bool ?? true
    }
    var transcriptionEngine: String { group("transcription")?["engine"] as? String ?? "xai" }
    var transcriptionLanguage: String { group("transcription")?["language"] as? String ?? "en" }
    var transcriptionStreaming: Bool { group("transcription")?["streaming"] as? Bool ?? true }
    var transcriptionKeyTerms: [String] { group("transcription")?["key_terms"] as? [String] ?? [] }

    var summaryEnabled: Bool {
        guard json != nil else { return false }
        return group("summary")?["enabled"] as? Bool ?? true
    }
    var summaryProvider: String { group("summary")?["provider"] as? String ?? "xai" }
    var summaryDestination: SummaryDestination {
        guard summaryEnabled else { return .disabled }
        return SummaryDestination(rawValue: summaryProvider) ?? .disabled
    }
    var summaryModel: String? { group("summary")?["model"] as? String }
    var summaryPrompt: String? {
        guard let prompt = group("summary")?["prompt"] as? String,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return prompt
    }

    var dictationEnabled: Bool { group("dictation")?["enabled"] as? Bool == true }
    var dictationHotkey: String { group("dictation")?["hotkey"] as? String ?? "right_option" }

    func library(environment: [String: String], store: any CredentialStore) -> LibraryConfig {
        guard let json else { return .disabled }
        return Config.library(json: json, environment: environment, store: store)
    }

    /// A provider key, or nil. No key resolves while the file can't be used,
    /// including one from the environment: the provider choices that go with
    /// it are unknown.
    func apiKey(_ name: String, environment: [String: String], store: any CredentialStore) -> String? {
        guard let json else { return nil }
        if let key = Credential(rawValue: name.lowercased()), key != .device_token {
            return key.resolve(in: json, environment: environment, store: store)
        }
        if let value = environment[name.uppercased() + "_API_KEY"], !value.isEmpty { return value }
        return text((json["api_keys"] as? [String: Any])?[name.lowercased()])
    }
}

/// Optional user config at ~/.config/quill/config.json:
///
///     {
///       "recordings_dir": "~/Recordings",
///       "transcription": { "enabled": true, "engine": "xai", "language": "en" },
///       "summary": { "enabled": true, "provider": "xai", "model": "grok-4.5", "prompt": "..." },
///       "api_keys": { "xai": "...", "anthropic": "..." },
///       "notes_dir": "~/Documents/Obsidian/Meetings",
///       "mic_voice_processing": true,
///       "dictation": { "enabled": true, "hotkey": "right_option" },
///       "on_stop": "my-hook"
///     }
///
/// Resolution order for the recordings root: --out flag > config file >
/// ~/Recordings. `on_stop` is a shell command spawned with the session
/// directory as its argument — after the transcript is written, or right
/// after recording when transcription is disabled.
///
/// API keys resolve as: environment variable first (XAI_API_KEY,
/// ANTHROPIC_API_KEY), then the `api_keys` dict. Keys are read from the
/// config file rather than the environment alone so the LaunchAgent works
/// without hand-editing its plist; keep the file readable only by you
/// (chmod 600 ~/.config/quill/config.json).
///
/// A file that exists but can't be read, isn't a JSON object, or gives a
/// known key the wrong type is never replaced by these defaults: see
/// `ConfigProblem`.
enum Config {
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quill/config.json")

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Recordings", isDirectory: true)

    static let folders = MacKeychain.sandboxed ? FolderAccess(json: current().folderSettings) : nil

    /// Read the settings file now. A file that can't be used is reported once
    /// on stderr and in the app; it is never silently replaced by defaults.
    static func current() -> ConfigSnapshot {
        let snapshot = ConfigSnapshot(state: ConfigState(contentsOf: path))
        if snapshot.problem != nil { _ = warned }
        return snapshot
    }

    private static let warned: Void = FileHandle.standardError.write(Data(
        "warning: \(path.path) can’t be used — transcription, summaries, sync and dictation are off until it’s repaired\n".utf8
    ))

    /// Why the settings file can't be used, or nil.
    static func problem() -> ConfigProblem? {
        current().problem
    }

    /// The configured recordings root, or nil if no config file / no key.
    static func recordingsDir() -> URL? {
        if let folders { return folders.recordings }
        return current().folder("recordings_dir")
    }

    static func library() -> LibraryConfig {
        current().library(environment: ProcessInfo.processInfo.environment, store: MacKeychain())
    }

    static func library(json: [String: Any], environment: [String: String], store: any CredentialStore) -> LibraryConfig {
        LibraryConfig(json["library"] as? [String: Any]) {
            libraryConnection(json: json, environment: environment, store: store)
        }
    }

    static func libraryConnection(json: [String: Any], environment: [String: String],
                                  store: any CredentialStore) -> LibraryConnection? {
        guard let settings = json["library"] as? [String: Any],
              let connection = LibraryConnection(settings, tokenOverride: Credential.device_token.resolve(
                in: json, environment: environment, store: store)) else { return nil }
        for provider in [Credential.xai, .anthropic] {
            if connection.token == provider.override(in: environment)
                || connection.token == provider.resolve(in: json, environment: [:], store: store) { return nil }
        }
        return connection
    }

    /// Shell command to spawn after each session's transcript is written (or
    /// after recording, if transcription is disabled), or nil.
    static func onStop() -> String? {
        MacKeychain.sandboxed ? nil : current().onStop
    }

    /// Whether finished recordings are transcribed automatically. Default on.
    static func transcriptionEnabled() -> Bool {
        current().transcriptionEnabled
    }

    /// Configured engine name: "xai" (cloud, default) or "parakeet" (local).
    /// Anything else gets a warning and the parakeet fallback.
    static func transcriptionEngine() -> String {
        current().transcriptionEngine
    }

    /// Language hint for the xAI STT "format" (inverse text normalization)
    /// pass. The model transcribes any language; this only formats numbers and
    /// currency. Parakeet ignores it.
    static func transcriptionLanguage() -> String {
        current().transcriptionLanguage
    }

    /// Notify when another app holds the mic for a sustained stretch while
    /// quill is idle — the calendar-free "looks like you're in a meeting"
    /// signal. Default on.
    static func meetingDetectEnabled() -> Bool {
        current().meetingDetect
    }

    /// Stream audio to xAI's WebSocket STT while recording, so stop-time
    /// transcription merges locked segments instead of batch-uploading whole
    /// tracks. Default on; only used with the xai engine. Reconnect gaps are
    /// batch-filled from the local recordings at stop.
    static func transcriptionStreaming() -> Bool {
        current().transcriptionStreaming
    }

    /// Key terms/concepts (names, jargon, project codewords) passed to the
    /// cloud STT as `keyterm` hints so they are spelled correctly. API limit:
    /// 100 terms of 50 chars each (enforced with a 400; XAISttEngine clamps).
    /// Empty when unset. Parakeet cannot accept hints and ignores this.
    static func transcriptionKeyTerms() -> [String] {
        current().transcriptionKeyTerms
    }

    /// Whether transcripts are summarized by an LLM after transcription.
    /// Default on — set false to skip the (optional, billed) API call.
    static func summaryEnabled() -> Bool {
        current().summaryEnabled
    }

    /// Summarization provider: "xai" (default) or "anthropic".
    static func summaryProvider() -> String {
        current().summaryProvider
    }

    static func summaryDestination() -> SummaryDestination {
        current().summaryDestination
    }

    /// Optional per-provider model override. Defaults: grok-4.5 (xai),
    /// claude-sonnet-5 (anthropic).
    static func summaryModel() -> String? {
        current().summaryModel
    }

    /// The model actually used for summarization: configured model or the
    /// provider default.
    static func summaryModelResolved(for destination: SummaryDestination) -> String {
        summaryModel() ?? (destination == .anthropic ? "claude-sonnet-5" : "grok-4.5")
    }

    /// Optional system-prompt override for the summarizer. The safety clause
    /// (transcript is untrusted data) is always appended — a custom prompt
    /// can't waive it. Unset by default.
    static func summaryPrompt() -> String? {
        current().summaryPrompt
    }

    /// Optional vault folder for meeting summaries. When set, a copy of
    /// every session's summary.md lands in it flat, named
    /// `quill-summary-<session>.md` (session = the timestamp+named folder,
    /// e.g. `2026-08-06-1430-test`), so an Obsidian vault (or plain
    /// Dropbox-style sync) can pick it up while transcripts and audio stay in
    /// the recordings root. Unset by default — notes live with their
    /// recordings.
    static func notesDir() -> URL? {
        if let folders { return folders.notes }
        return current().folder("notes_dir")
    }

    /// API key for a provider ("xai", "anthropic"). Environment variable
    /// (XAI_API_KEY / ANTHROPIC_API_KEY) wins over the config file, so
    /// terminal runs can override what the LaunchAgent uses.
    static func apiKey(_ name: String) -> String? {
        current().apiKey(name, environment: ProcessInfo.processInfo.environment, store: MacKeychain())
    }

    /// Push-to-talk dictation: hold right option to capture, release to paste
    /// at the cursor. Default off. Uses the configured transcription engine.
    /// Requires Input Monitoring (global hotkey) and Accessibility (consuming
    /// the key + synthetic ⌘V paste).
    static func dictationEnabled() -> Bool {
        !MacKeychain.sandboxed && current().dictationEnabled
    }

    /// Dictation hotkey name. Only "right_option" is supported — hold to
    /// talk, release to paste. The key is consumed (left option is unchanged).
    static func dictationHotkey() -> String {
        current().dictationHotkey
    }

    /// Apple voice processing (acoustic echo cancellation) on the mic, so
    /// speaker playback doesn't bleed into the mic track and get transcribed
    /// as "me". Default off — the live voice unit ducks all other playback,
    /// and on headphones there's no echo to cancel anyway. Set true when
    /// recording meetings through the speakers.
    static func micVoiceProcessing() -> Bool {
        current().micVoiceProcessing
    }

    /// Resolve the recordings root from an optional CLI override.
    static func resolveRoot(cliOverride: String?) -> URL {
        if let cliOverride {
            return URL(
                fileURLWithPath: (cliOverride as NSString).expandingTildeInPath,
                isDirectory: true
            )
        }
        return recordingsDir() ?? defaultRoot
    }
}
