import Foundation

/// Where setup stands on this Mac. Kept in UserDefaults, so each build (the
/// local app and the sandboxed one have separate defaults) runs it once.
struct FirstRunProgress {
    enum Step: String, CaseIterable {
        case welcome, folders, processing, permissions, login, done

        var title: String {
            switch self {
            case .welcome: "Welcome to Quilla"
            case .folders: "Where meetings live"
            case .processing: "Transcripts and summaries"
            case .permissions: "Permissions"
            case .login: "Starting up"
            case .done: "You’re set"
            }
        }
    }

    let defaults: UserDefaults

    var completed: Bool {
        get { defaults.bool(forKey: "firstRun.completed") }
        nonmutating set { defaults.set(newValue, forKey: "firstRun.completed") }
    }

    /// The step to show: where the user left off, or the beginning.
    var step: Step {
        get { defaults.string(forKey: "firstRun.step").flatMap(Step.init(rawValue:)) ?? .welcome }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "firstRun.step") }
    }

    /// Setup has been begun (a step was reached) and not finished or skipped.
    var started: Bool { defaults.string(forKey: "firstRun.step") != nil }

    /// Setup opens by itself on a Mac that has never been set up (no settings
    /// file yet), and comes back until it is finished or skipped once it has
    /// been begun. An install that already has settings and never began setup
    /// is treated as set up. Never when launched in the background at login,
    /// and never over a settings file that needs repair first.
    func opensAtLaunch(config: ConfigState, hidden: Bool) -> Bool {
        guard !completed else { return false }
        switch config {
        case .broken:
            return false
        case .ready where !started:
            completed = true
            return false
        case .missing, .ready:
            return !hidden
        }
    }

    func steps(loginAvailable: Bool) -> [Step] {
        Step.allCases.filter { $0 != .login || loginAvailable }
    }

    func finish() {
        completed = true
        defaults.removeObject(forKey: "firstRun.step")
    }

    func restart() {
        completed = false
        step = .welcome
    }
}

/// How meetings are processed, as the three plain choices setup offers.
struct ProcessingChoice: Equatable {
    enum Transcription: String, CaseIterable { case xai, parakeet, off }
    enum Summary: String, CaseIterable { case xai, anthropic, off }

    var transcription: Transcription
    var summary: Summary

    init(transcription: Transcription = .xai, summary: Summary = .xai) {
        self.transcription = transcription
        self.summary = summary
    }

    init(_ values: SettingsValues) {
        transcription = !values.transcribe ? .off : values.engine == "xai" ? .xai : .parakeet
        // An unsupported provider means no summaries today; setup must not
        // turn that into sending transcripts to xAI.
        summary = !values.summarize || !["xai", "anthropic"].contains(values.provider) ? .off
            : values.provider == "anthropic" ? .anthropic : .xai
    }

    func apply(to values: inout SettingsValues) {
        values.transcribe = transcription != .off
        if transcription != .off { values.engine = transcription.rawValue }
        values.summarize = summary != .off
        if summary != .off, values.provider != summary.rawValue {
            values.provider = summary.rawValue
            values.model = ""
        }
    }

    /// The providers this choice needs a key for.
    var keys: [Credential] {
        var keys: [Credential] = []
        if transcription == .xai || (summary == .xai && transcription != .off) { keys.append(.xai) }
        if summary == .anthropic && transcription != .off { keys.append(.anthropic) }
        return keys
    }

    /// One sentence on what leaves this Mac under this choice.
    var disclosure: String {
        switch (transcription, summary) {
        case (.off, _):
            return "Nothing leaves this Mac. Recordings stay as audio."
        case (.parakeet, .off):
            return "Nothing leaves this Mac. Audio is transcribed here."
        case (.parakeet, let summary):
            return "Audio is transcribed on this Mac. The transcript goes to \(summary == .anthropic ? "Anthropic" : "xAI") for a summary, along with any meeting notes."
        case (.xai, .off):
            return "Audio goes to xAI for transcription. Nothing else is sent."
        case (.xai, let summary):
            return "Audio goes to xAI for transcription. The transcript goes to \(summary == .anthropic ? "Anthropic" : "xAI") for a summary, along with any meeting notes."
        }
    }
}

/// Checks a key's shape as it is typed. Nothing is sent anywhere.
enum KeyFormat {
    struct Verdict: Equatable {
        let message: String
        /// A blocking verdict can't be saved; the others are only a nudge.
        let blocks: Bool
    }

    static func check(_ value: String, for key: Credential) -> Verdict? {
        guard !value.isEmpty else { return nil }
        guard value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return Verdict(message: "Keys have no spaces or line breaks. Paste the key by itself.", blocks: true)
        }
        guard key.accepts(value) else {
            return Verdict(message: key == .device_token ? "That looks like a provider key, not a library device token."
                                : "That looks like a key for a different provider.", blocks: true)
        }
        let lower = value.lowercased()
        switch key {
        case .xai where !lower.hasPrefix("xai-"):
            return Verdict(message: "xAI keys usually start with “xai-”. Check that this is the right key.", blocks: false)
        case .anthropic where !lower.hasPrefix("sk-ant-"):
            return Verdict(message: "Anthropic keys usually start with “sk-ant-”. Check that this is the right key.", blocks: false)
        default:
            return value.count < 20 && key != .device_token
                ? Verdict(message: "That is shorter than a provider key usually is.", blocks: false) : nil
        }
    }
}

/// What a settings file from an earlier Quill install offers this one. The
/// file is read on this Mac and nothing in it is sent anywhere; the preview
/// names what was found without showing any key, token, address or prompt.
struct ConfigImport: Equatable {
    enum Failure: Error, Equatable {
        case unreadable
        case notSettings
        case value(String)

        var message: String {
            switch self {
            case .unreadable: "Quilla couldn’t read that file."
            case .notSettings: "That file isn’t a Quill settings file."
            case .value(let key): "That settings file has an unexpected value for “\(key)”, so nothing was imported."
            }
        }
    }

    struct Item: Equatable, Identifiable {
        let id: String
        let title: String
        let detail: String
        let imported: Bool
    }

    let items: [Item]
    /// The current settings with everything importable applied. Saving this
    /// through `SettingsDocument` moves the keys into Keychain.
    let values: SettingsValues
    /// Folders the old install used. A sandboxed build has to be granted each
    /// through the system folder dialog, so they are only suggestions.
    let recordings: String?
    let notes: String?

    var importsAnything: Bool { items.contains(where: \.imported) }
    var suggestsFolders: Bool { recordings != nil || notes != nil }

    init(data: Data, into current: SettingsValues, sandboxed: Bool, home: String = NSHomeDirectory()) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw data.isEmpty ? Failure.unreadable : Failure.notSettings
        }
        let json = object.filter { !($0.value is NSNull) }
        let known = ["recordings_dir", "notes_dir", "transcription", "summary", "api_keys", "library", "dictation",
                     "mic_voice_processing", "meeting_detect", "on_stop", "mac_keychain"]
        guard known.contains(where: { json[$0] != nil }) else { throw Failure.notSettings }
        if let key = ConfigSchema.invalidKey(in: json) { throw Failure.value(key) }
        let old = try SettingsValues(json: json, mic: current.mic)
        var values = current
        var items: [Item] = []
        var recordings: String?
        var notes: String?

        func tilde(_ path: String) -> String {
            path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        }
        func suggestedPath(_ path: String) -> String {
            path.hasPrefix("~/") ? home + path.dropFirst() : path
        }
        func add(_ id: String, _ title: String, _ detail: String, imported: Bool = true) {
            items.append(Item(id: id, title: title, detail: detail, imported: imported))
        }

        for (key, name) in [(Credential.xai, "xAI key"), (.anthropic, "Anthropic key")] {
            if let value = key.fileValue(in: json), !value.contains("REPLACE_WITH") {
                if let verdict = KeyFormat.check(value, for: key), verdict.blocks {
                    add(key.rawValue, name, "Found, but it isn’t a usable key. Enter it in Transcripts and summaries.", imported: false)
                } else {
                    values.credentials[key] = SecretEdit(value: value)
                    add(key.rawValue, name, "Found. It will be saved in this Mac’s Keychain.")
                }
            } else if key.reference(in: json) != nil {
                add(key.rawValue, name, "Kept in the other install’s Keychain, which this app can’t read. Enter it in Transcripts and summaries.",
                    imported: false)
            }
        }

        // A value the old install tolerated but Settings would refuse is left
        // behind and named, so one odd field doesn't fail the whole import.
        var skipped: [String] = []
        if json["transcription"] != nil {
            values.transcribe = old.transcribe
            values.engine = old.engine
            values.stream = old.stream
            if SettingsDocument.problem(language: old.language) == nil {
                values.language = old.language
            } else {
                skipped.append("language hint")
            }
            var terms = 0
            if SettingsDocument.problem(terms: old.terms) == nil {
                values.terms = old.terms
                terms = SettingsDocument.terms(old.terms).count
            } else {
                skipped.append("key terms")
            }
            var detail = !old.transcribe ? "Off" : old.engine == "xai" ? "xAI (cloud)" : "On this Mac (Parakeet)"
            if old.transcribe && terms > 0 { detail += terms == 1 ? ", 1 key term" : ", \(terms) key terms" }
            add("transcription", "Transcription", detail + ".")
        }
        if json["summary"] != nil {
            values.summarize = old.summarize
            values.provider = old.provider
            values.prompt = old.prompt
            let model = SettingsDocument.problem(model: old.model) == nil
            values.model = model ? old.model : ""
            if !model { skipped.append("summary model") }
            var detail = !old.summarize ? "Off" : old.provider == "anthropic" ? "Anthropic" : old.provider == "xai" ? "xAI" : "Unsupported provider, so off"
            if old.summarize && model && !old.model.isEmpty { detail += ", your chosen model" }
            if old.summarize && !old.prompt.isEmpty { detail += ", your custom instructions" }
            add("summary", "Summaries", detail + ".")
        }
        if !skipped.isEmpty {
            add("skipped", "Left behind", "The \(skipped.joined(separator: ", ")) in that file \(skipped.count == 1 ? "isn’t" : "aren’t") in a form Quilla accepts. Set \(skipped.count == 1 ? "it" : "them") in Settings.",
                imported: false)
        }
        if json["mic_voice_processing"] != nil || json["meeting_detect"] != nil {
            if json["mic_voice_processing"] != nil { values.voice = old.voice }
            if json["meeting_detect"] != nil { values.detection = old.detection }
            add("recording", "Recording options",
                "Echo reduction \(values.voice ? "on" : "off"), meeting detection \(values.detection ? "on" : "off").")
        }

        let token = Credential.device_token
        if !old.endpoint.isEmpty {
            values.endpoint = old.endpoint
            values.sync = false
            if let value = token.fileValue(in: json), KeyFormat.check(value, for: token)?.blocks != true {
                values.credentials[token] = SecretEdit(value: value)
                add("sync", "Library sync", "Library address and device token found. Sync stays off until you turn it on in Settings → Library Sync.")
            } else {
                add("sync", "Library sync", "Library address found. Add this Mac’s device token in Settings → Library Sync to use it; sync stays off until then.")
            }
        }

        if !old.recordings.isEmpty {
            recordings = suggestedPath(old.recordings)
            add("recordings", "Recordings folder",
                sandboxed ? "\(tilde(recordings ?? "")). Choose it in the next step so macOS lets Quilla use it."
                          : "\(tilde(recordings ?? "")).", imported: !sandboxed)
            if !sandboxed { values.recordings = old.recordings }
        }
        if !old.notes.isEmpty {
            notes = suggestedPath(old.notes)
            add("notes", "Summary copies",
                sandboxed ? "\(tilde(notes ?? "")). Choose it in the next step so macOS lets Quilla use it."
                          : "\(tilde(notes ?? "")).", imported: !sandboxed)
            if !sandboxed { values.notes = old.notes }
        }

        if old.dictate {
            if sandboxed {
                add("dictation", "Dictation", "Not available in this build of Quilla.", imported: false)
            } else {
                values.dictate = true
                values.hotkey = old.hotkey
                add("dictation", "Dictation", "On.")
            }
        }
        if let command = json["on_stop"] as? String, !command.isEmpty {
            add("hook", "Stop command", sandboxed ? "Not available in this build of Quilla."
                : "Not imported. Add it again in Settings → Advanced if you still want it.", imported: false)
        }
        self.values = values
        self.items = items
        self.recordings = recordings
        self.notes = notes
    }
}

/// Counts what is already in a folder the user picked for recordings, so
/// setup can say what choosing it means. Looks at names only.
enum ExistingRecordings {
    static func count(in folder: URL, limit: Int = 5000) -> Int {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return 0 }
        var count = 0
        for entry in entries.prefix(limit)
        where FileManager.default.fileExists(atPath: entry.appendingPathComponent("meta.json").path) {
            count += 1
        }
        return count
    }

    static func promise(_ count: Int) -> String {
        let found = count == 0 ? "" : count == 1 ? "Quilla found 1 earlier meeting here and will show it in your library. "
            : "Quilla found \(count) earlier meetings here and will show them in your library. "
        return found + "Quilla only reads what is already in this folder. It never transcribes, summarizes, uploads, moves or changes an earlier meeting unless you ask for that meeting."
    }
}
