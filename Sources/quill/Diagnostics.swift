import Foundation

/// Everything Settings → Diagnostics knows about this Mac's setup, as plain
/// states and counts. Nothing here holds a meeting name, transcript text, a
/// key, a token or a server address, so the report built from it is safe to
/// paste anywhere.
struct DiagnosticFacts: Equatable {
    enum Permission: Equatable { case allowed, denied, notAsked, unknown }
    enum KeySource: Equatable { case none, placeholder, environment, keychain, file, unreadable }
    enum Sync: Equatable { case off, invalid, on }

    struct Folder: Equatable {
        var path: String
        var usable: Bool
    }

    struct Storage: Equatable {
        var meetings: Int
        var bytes: Int64
        var incomplete = false
    }

    var version = ""
    var build = ""
    var system = ""
    var sandboxed = false
    /// The user's real home, for shortening paths on screen. A sandboxed
    /// app's own home is its container, so the probe supplies this.
    var home = NSHomeDirectory()
    /// Where recordings go when no folder was chosen.
    var defaultRecordings = ""

    var settingsProblem: ConfigProblem?
    var settingsMissing = false
    var keys: [Credential: KeySource] = [:]
    var transcribe = false
    var engine = "xai"
    var modelReady: Bool?
    var summary = SummaryDestination.disabled
    var summaryModel = ""
    var summaryModelChosen = false
    var sync = Sync.off
    var syncStatus: String?
    var dictation = false
    /// Another Quilla (the local build next to the sandboxed one, or the
    /// reverse) is running. Their recorder locks don't see each other.
    var otherRecorder = false

    var microphone = Permission.unknown
    var notifications = Permission.unknown
    var inputMonitoring = false
    var accessibility = false

    var recordings = Folder(path: "", usable: false)
    var rootOverride = false
    var notes: Folder?
    var folderGuidance: String?
    var storage: Storage?
    var storageUnavailable = false

    static func source(of key: Credential, in json: [String: Any], environment: [String: String],
                       store: any CredentialStore) -> KeySource {
        if let value = key.override(in: environment), !value.isEmpty { return .environment }
        if let value = key.fileValue(in: json) { return value.contains("REPLACE_WITH") ? .placeholder : .file }
        guard let id = key.reference(in: json) else { return .none }
        return store.read(id, for: key.rawValue) == nil ? .unreadable : .keychain
    }

    /// Fill in everything that comes from the settings file.
    mutating func read(_ config: ConfigSnapshot, environment: [String: String], store: any CredentialStore) {
        settingsProblem = config.problem
        if case .missing = config.state { settingsMissing = true } else { settingsMissing = false }
        let json = config.json ?? [:]
        for key in Credential.allCases {
            keys[key] = Self.source(of: key, in: json, environment: environment, store: store)
        }
        transcribe = config.transcriptionEnabled
        engine = config.transcriptionEngine
        summary = config.summaryDestination
        summaryModel = config.summaryModel ?? (summary == .anthropic ? "claude-sonnet-5" : "grok-4.5")
        summaryModelChosen = config.summaryModel != nil
        switch config.library(environment: environment, store: store) {
        case .disabled: sync = .off
        case .invalid: sync = .invalid
        case .enabled: sync = .on
        }
        dictation = !sandboxed && config.dictationEnabled
    }
}

struct Diagnostics: Equatable {
    enum Level: String, Equatable { case ok, info, attention }

    enum Fix: Equatable {
        /// An anchor in System Settings → Privacy & Security.
        case privacy(String)
        case notifications
        /// A pane of Quilla's own Settings, by its title.
        case pane(String)
    }

    struct Row: Equatable, Identifiable {
        let id: String
        let title: String
        let level: Level
        /// What Settings shows. May name a folder or a model.
        let detail: String
        var fix: Fix?
        /// What the copied report says instead, when `detail` holds something
        /// the user typed or chose (a path, a model name).
        var reported: String?
    }

    struct Section: Equatable, Identifiable {
        let id: String
        let title: String
        var rows: [Row]
    }

    let headline: String
    let sections: [Section]

    var needsAttention: Int {
        sections.reduce(0) { $0 + $1.rows.filter { $0.level == .attention }.count }
    }

    var displaySections: [Section] {
        let issues = sections.flatMap(\.rows).filter { $0.level == .attention }
        let remaining = sections.compactMap { section -> Section? in
            let rows = section.rows.filter { $0.level != .attention }
            return rows.isEmpty ? nil : Section(id: section.id, title: section.title, rows: rows)
        }
        if issues.isEmpty { return remaining }
        return [Section(id: "attention", title: "Needs attention", rows: issues)] + remaining
    }

    init(_ facts: DiagnosticFacts) {
        let kind = facts.sandboxed ? "App Store sandbox build" : "Local build"
        let version = facts.version.isEmpty ? "Quilla" : "Quilla \(facts.version)"
        headline = [facts.build.isEmpty ? version : "\(version) (\(facts.build))", kind, facts.system]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        sections = [
            Section(id: "permissions", title: "Permissions", rows: Self.permissions(facts)),
            Section(id: "setup", title: "Setup", rows: Self.setup(facts)),
            Section(id: "storage", title: "Storage", rows: Self.storage(facts)),
        ]
    }

    /// A folder described without naming it, for the copied report.
    private static func kind(_ path: String, standard: String) -> String {
        if !standard.isEmpty && path == standard { return "the default folder" }
        return path.hasPrefix("/Volumes/") ? "a folder you chose on another volume" : "a folder you chose"
    }

    private static func tilde(_ path: String, home: String) -> String {
        guard !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private static func permissions(_ facts: DiagnosticFacts) -> [Row] {
        var rows: [Row] = []
        switch facts.microphone {
        case .allowed:
            rows.append(Row(id: "microphone", title: "Microphone", level: .ok, detail: "Allowed."))
        case .denied:
            rows.append(Row(id: "microphone", title: "Microphone", level: .attention,
                            detail: "Not allowed. Quilla can’t record you until it’s turned on in System Settings.",
                            fix: .privacy("Privacy_Microphone")))
        case .notAsked:
            rows.append(Row(id: "microphone", title: "Microphone", level: .info,
                            detail: "macOS asks the first time you record."))
        case .unknown:
            break
        }
        rows.append(Row(id: "system-audio", title: "System audio", level: .info,
                        detail: "macOS asks the first time you record and doesn’t let apps check afterwards. If other people are missing from a recording, allow Quilla under Screen & System Audio Recording.",
                        fix: .privacy("Privacy_ScreenCapture")))
        switch facts.notifications {
        case .allowed:
            rows.append(Row(id: "notifications", title: "Notifications", level: .ok, detail: "Allowed."))
        case .denied:
            rows.append(Row(id: "notifications", title: "Notifications", level: .info,
                            detail: "Off. Quilla won’t tell you when a recording stops by itself or fails.",
                            fix: .notifications))
        case .notAsked:
            rows.append(Row(id: "notifications", title: "Notifications", level: .info, detail: "Not asked yet."))
        case .unknown:
            break
        }
        if facts.dictation {
            rows.append(Row(id: "input-monitoring", title: "Input Monitoring", level: facts.inputMonitoring ? .ok : .attention,
                            detail: facts.inputMonitoring ? "Allowed." : "Needed for the hold-to-talk dictation key.",
                            fix: facts.inputMonitoring ? nil : .privacy("Privacy_ListenEvent")))
            rows.append(Row(id: "accessibility", title: "Accessibility", level: facts.accessibility ? .ok : .attention,
                            detail: facts.accessibility ? "Allowed." : "Needed to paste dictated text at the cursor.",
                            fix: facts.accessibility ? nil : .privacy("Privacy_Accessibility")))
        }
        return rows
    }

    private static func keyDetail(_ source: DiagnosticFacts.KeySource) -> String {
        switch source {
        case .none: "no key"
        case .placeholder: "example placeholder"
        case .environment: "key from the environment"
        case .keychain: "key in Keychain"
        case .file: "key in the settings file"
        case .unreadable: "key missing from Keychain"
        }
    }

    private static func setup(_ facts: DiagnosticFacts) -> [Row] {
        var rows: [Row] = []
        if let problem = facts.settingsProblem {
            rows.append(Row(id: "settings", title: "Settings file", level: .attention,
                            detail: "\(problem.explanation) Transcription, summaries, sync and dictation are off until it’s repaired."))
        } else {
            rows.append(Row(id: "settings", title: "Settings file", level: facts.settingsMissing ? .info : .ok,
                            detail: facts.settingsMissing ? "Not created yet. Quilla is using its defaults." : "OK."))
        }

        if facts.otherRecorder {
            rows.append(Row(id: "other-recorder", title: "Second recorder", level: .attention,
                            detail: "Another copy of Quilla is running. Quit one of them so a meeting isn’t recorded twice."))
        }

        let recordings = tilde(facts.recordings.path, home: facts.home)
        let recordingsKind = kind(facts.recordings.path, standard: facts.defaultRecordings)
        let override = facts.rootOverride ? " (set by --out for this launch)." : "."
        if facts.recordings.usable {
            rows.append(Row(id: "recordings", title: "Recordings folder", level: .ok,
                            detail: recordings + override, reported: recordingsKind.capitalizedFirst + override))
        } else {
            rows.append(Row(id: "recordings", title: "Recordings folder", level: .attention,
                            detail: facts.folderGuidance ?? "Quilla can’t write to \(recordings). Choose a folder in Recording.",
                            fix: .pane("Recording"),
                            reported: facts.folderGuidance ?? "Quilla can’t write to \(recordingsKind). Choose a folder in Recording."))
        }
        if let notes = facts.notes {
            let path = tilde(notes.path, home: facts.home)
            let notesKind = kind(notes.path, standard: "")
            rows.append(Row(id: "notes", title: "Summary copies", level: notes.usable ? .ok : .attention,
                            detail: notes.usable ? "\(path)." : "Quilla can’t write to \(path). Choose the folder again in Recording.",
                            fix: notes.usable ? nil : .pane("Recording"),
                            reported: notes.usable ? notesKind.capitalizedFirst + "."
                                : "Quilla can’t write to \(notesKind). Choose the folder again in Recording."))
        }
        if facts.recordings.usable, let guidance = facts.folderGuidance {
            rows.append(Row(id: "folder-access", title: "Folder access", level: .attention, detail: guidance,
                            fix: .pane("Recording")))
        }

        let xai = facts.keys[.xai] ?? .none
        if facts.settingsProblem != nil {
            rows.append(Row(id: "transcription", title: "Transcription", level: .info, detail: "Off until the settings file is repaired."))
        } else if !facts.transcribe {
            rows.append(Row(id: "transcription", title: "Transcription", level: .info,
                            detail: "Off. Recordings stay as audio on this Mac."))
        } else if facts.engine == "xai" {
            switch xai {
            case .none:
                rows.append(Row(id: "transcription", title: "Transcription", level: .attention,
                                detail: "xAI is selected but no key is saved, so recordings aren’t transcribed.",
                                fix: .pane("API Keys")))
            case .placeholder:
                rows.append(Row(id: "transcription", title: "Transcription", level: .attention,
                                detail: "The xAI key is still the placeholder from the example file, so recordings aren’t transcribed.",
                                fix: .pane("API Keys")))
            case .unreadable:
                rows.append(Row(id: "transcription", title: "Transcription", level: .attention,
                                detail: "The saved xAI key can’t be read from Keychain. Enter it again in API Keys.",
                                fix: .pane("API Keys")))
            default:
                rows.append(Row(id: "transcription", title: "Transcription", level: .ok,
                                detail: "xAI (cloud), \(keyDetail(xai))."))
            }
        } else {
            rows.append(Row(id: "transcription", title: "Transcription", level: facts.modelReady == false ? .info : .ok,
                            detail: facts.modelReady == false
                                ? "On this Mac (Parakeet). The model, about 600 MB, downloads the first time it’s used."
                                : "On this Mac (Parakeet)."))
        }

        if facts.settingsProblem == nil {
            if !facts.transcribe || facts.summary == .disabled {
                rows.append(Row(id: "summaries", title: "Summaries", level: .info,
                                detail: facts.transcribe ? "Off." : "Off while transcription is off."))
            } else {
                let provider = facts.summary == .anthropic ? Credential.anthropic : .xai
                let name = facts.summary == .anthropic ? "Anthropic" : "xAI"
                let source = facts.keys[provider] ?? .none
                if [.none, .placeholder, .unreadable].contains(source) {
                    rows.append(Row(id: "summaries", title: "Summaries", level: .attention,
                                    detail: source == .unreadable
                                        ? "The saved \(name) key can’t be read from Keychain. Enter it again in API Keys."
                                        : "\(name) is selected but no usable key is saved, so summaries are skipped.",
                                    fix: .pane("API Keys")))
                } else {
                    rows.append(Row(id: "summaries", title: "Summaries", level: .ok,
                                    detail: "\(name), \(facts.summaryModel), \(keyDetail(source)).",
                                    reported: "\(name), \(facts.summaryModelChosen ? "a model you chose" : "default model"), \(keyDetail(source))."))
                }
            }
            switch facts.sync {
            case .off:
                rows.append(Row(id: "sync", title: "Library sync", level: .info, detail: "Off."))
            case .invalid:
                rows.append(Row(id: "sync", title: "Library sync", level: .attention,
                                detail: "Turned on, but the library URL or device token is missing or invalid, so nothing is uploaded.",
                                fix: .pane("Library Sync")))
            case .on:
                let counts = facts.syncStatus.map { " " + $0 } ?? ""
                let token = keyDetail(facts.keys[.device_token] ?? .none).replacingOccurrences(of: "key", with: "token")
                rows.append(Row(id: "sync", title: "Library sync", level: .ok, detail: "On, \(token).\(counts)"))
            }
        }
        if facts.keys.values.contains(where: { $0 == .file || $0 == .placeholder }) {
            rows.append(Row(id: "plaintext", title: "Keys in the settings file", level: .info,
                            detail: "A key or token is stored as plain text in the settings file. Enter it again in Settings to move it to Keychain.",
                            fix: .pane("API Keys")))
        }
        return rows
    }

    private static func storage(_ facts: DiagnosticFacts) -> [Row] {
        guard facts.recordings.usable else { return [] }
        if facts.storageUnavailable {
            return [Row(id: "storage", title: "Recordings", level: .info,
                        detail: "Couldn’t measure the recordings folder. Check that it’s still connected and try again.")]
        }
        guard let storage = facts.storage else {
            return [Row(id: "storage", title: "Recordings", level: .info, detail: "Measuring…")]
        }
        let size = ByteCountFormatter.string(fromByteCount: storage.bytes, countStyle: .file)
        let meetings = storage.meetings == 1 ? "1 meeting" : "\(storage.meetings) meetings"
        let detail = storage.incomplete
            ? "\(meetings) found. \(size) in readable subfolders. Some files couldn’t be counted."
            : "\(meetings). Files in all visible subfolders total \(size)."
        return [Row(id: "storage", title: "Recordings", level: .info, detail: detail)]
    }

    /// The report Copy Report puts on the pasteboard.
    func report(at date: Date = Date()) -> String {
        let stamp = ISO8601DateFormatter().string(from: date)
        var lines = ["Quilla diagnostics", headline, stamp]
        for section in sections where !section.rows.isEmpty {
            lines.append("")
            lines.append(section.title)
            for row in section.rows {
                let mark = switch row.level {
                case .ok: "ok"
                case .info: "--"
                case .attention: "!!"
                }
                lines.append("  [\(mark)] \(row.title): \(row.reported ?? row.detail)")
            }
        }
        lines.append("")
        lines.append("No meeting names, transcript text, keys, tokens, folder names or server addresses are included.")
        return lines.joined(separator: "\n") + "\n"
    }
}

enum StorageUsage {
    /// Count the meetings in a recordings root (folders holding a meta.json)
    /// and the bytes under all of its folders. Reads names and sizes only;
    /// never opens a file.
    static func measure(_ root: URL) -> DiagnosticFacts.Storage? {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return nil }
        var meetings = 0
        var bytes: Int64 = 0
        var incomplete = false
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
        for entry in entries {
            guard !Task.isCancelled else { return nil }
            guard let info = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                incomplete = true
                continue
            }
            guard info.isDirectory == true, info.isSymbolicLink != true else { continue }
            guard let walker = files.enumerator(at: entry, includingPropertiesForKeys: Array(keys),
                                                options: [], errorHandler: { _, _ in
                incomplete = true
                return true
            }) else {
                incomplete = true
                continue
            }
            for case let file as URL in walker {
                guard !Task.isCancelled else { return nil }
                guard let values = try? file.resourceValues(forKeys: keys) else {
                    incomplete = true
                    continue
                }
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                if walker.level == 1, file.lastPathComponent == "meta.json" { meetings += 1 }
                guard let size = values.fileSize else { incomplete = true; continue }
                let sum = bytes.addingReportingOverflow(Int64(size))
                guard !sum.overflow else { return nil }
                bytes = sum.partialValue
            }
        }
        return DiagnosticFacts.Storage(meetings: meetings, bytes: bytes, incomplete: incomplete)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
