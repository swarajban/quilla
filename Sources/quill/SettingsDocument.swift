import Foundation

enum SettingsError: String, Error {
    case malformed = "The configuration is malformed. Repair it outside Quilla, then reopen Settings."
    case file = "Can’t access the configuration safely. Check its permissions and try again."
    case link = "The configuration is a link, or has a second name elsewhere. Quilla only edits a plain file of its own: change the original outside Quilla."
    case conflict = "Settings changed elsewhere. Close and reopen this window before saving."
    case busy = "Wait for recording, processing, sync or dictation to finish before saving."
    case credential = "Enter a key or token without spaces or control characters."
    case credentialRole = "Use a different credential for each provider and a separate device token for the library."
    case unavailable = "Can’t verify a saved Keychain credential. Check access before using another key or token."
    case keychain = "Keychain couldn’t save the credential. Check access and try again."
    case endpoint = "Use an HTTPS library URL without credentials, query or fragment."
    case token = "Add a valid device token before enabling sync."
    case destination = "Replace or clear the saved token before changing the library URL."
    case override = "Remove the library token environment override before changing the URL."
    case folder = "Use an absolute folder path, a ~/ path, or choose a folder."
    case bookmark = "Choose the folder again to grant access."
    case terms = "Use up to 100 key terms, one per line, at most 50 characters each."
    case language = "Enter a language code such as en or fr."
    case model = "Use a model ID without spaces, or leave it empty for the default."
    case hook = "Use a single line for the stop command."
}

struct SecretEdit: Equatable {
    var value = ""
    var clear = false
    var changed: Bool { clear || !value.isEmpty }
}

struct SettingsValues: Equatable {
    var recordings = ""
    var notes = ""
    var mic: String?
    var voice = false
    var detection = true
    var transcribe = true
    var engine = "xai"
    var language = "en"
    var stream = true
    var terms = ""
    var summarize = true
    var provider = "xai"
    var model = ""
    var prompt = ""
    var sync = false
    var endpoint = ""
    var dictate = false
    var hotkey = "right_option"
    var hook = SecretEdit()
    var credentials: [Credential: SecretEdit] = [:]
    var bookmarks: [String: String] = [:]

    init(json: [String: Any], mic: String?) throws {
        guard ConfigSchema.invalidKey(in: json) == nil else { throw SettingsError.malformed }
        self.mic = mic
        func group(_ key: String) -> [String: Any] {
            json[key] as? [String: Any] ?? [:]
        }
        func read<T>(_ dict: [String: Any], _ key: String, _ fallback: T) -> T {
            dict[key] as? T ?? fallback
        }
        let speech = group("transcription")
        let summary = group("summary")
        let library = group("library")
        let dictation = group("dictation")
        recordings = read(json, "recordings_dir", "")
        notes = read(json, "notes_dir", "")
        voice = read(json, "mic_voice_processing", voice)
        detection = read(json, "meeting_detect", detection)
        transcribe = read(speech, "enabled", transcribe)
        engine = read(speech, "engine", engine)
        language = read(speech, "language", language)
        stream = read(speech, "streaming", stream)
        terms = read(speech, "key_terms", [String]()).joined(separator: "\n")
        summarize = read(summary, "enabled", summarize)
        provider = read(summary, "provider", provider)
        model = read(summary, "model", "")
        prompt = read(summary, "prompt", "")
        sync = read(library, "enabled", sync)
        let url = read(library, "base_url", "")
        endpoint = LibraryConfig.validURL(url) == nil ? "" : url
        dictate = read(dictation, "enabled", dictate)
        hotkey = read(dictation, "hotkey", hotkey)
    }
}

struct SettingsDocument {
    let file: SettingsFile
    let initial: SettingsValues
    let environment: [String: String]
    let vault: any CredentialStore
    let sandboxed: Bool

    init(url: URL, mic: String?, environment: [String: String], vault: any CredentialStore, sandboxed: Bool) throws {
        file = try SettingsFile(url: url)
        initial = try SettingsValues(json: file.json, mic: mic)
        self.environment = environment
        self.vault = vault
        self.sandboxed = sandboxed
    }

    /// The saved stop command. It runs with the user's own rights, so
    /// Settings shows it in full rather than hiding it like a key.
    var hook: String? {
        guard let command = file.json["on_stop"] as? String, !command.isEmpty else { return nil }
        return command
    }

    var hasHook: Bool { hook != nil }

    func has(_ key: Credential) -> Bool {
        key.fileValue(in: file.json) != nil || key.reference(in: file.json) != nil
    }

    func status(_ key: Credential) -> String {
        var source = "Not set"
        if key.fileValue(in: file.json) != nil {
            source = "Saved in config"
        } else if key.reference(in: file.json) != nil {
            source = "Configured in Keychain"
        }
        if let value = key.override(in: environment) {
            let active = value.isEmpty ? "Empty override" : "Using"
            source = "\(active) \(key.variable)" + (has(key) ? " · \(source)" : "")
        }
        return source
    }

    /// What this draft changes that only takes effect the next time Quilla
    /// starts, in the words Settings uses to say so.
    func restartReasons(_ draft: SettingsValues) -> [String] {
        var reasons: [String] = []
        if draft.recordings != initial.recordings || draft.bookmarks["recordings_dir"] != nil {
            reasons.append("the recordings folder")
        }
        if sandboxed && (draft.notes != initial.notes || draft.bookmarks["notes_dir"] != nil) {
            reasons.append("the folder for summary copies")
        }
        if draft.detection != initial.detection { reasons.append("meeting detection") }
        if !sandboxed && (draft.dictate != initial.dictate || draft.hotkey != initial.hotkey) {
            reasons.append("dictation")
        }
        return reasons
    }

    static func restartNotice(_ reasons: [String]) -> String {
        let list = reasons.count < 2 ? reasons.joined()
            : reasons.dropLast().joined(separator: ", ") + " and " + (reasons.last ?? "")
        return list.prefix(1).uppercased() + list.dropFirst()
            + (reasons.count == 1 ? " takes" : " take") + " effect the next time Quilla starts. Everything else is already in use."
    }

    func save(_ draft: SettingsValues, currentMic: String?, idle: Bool, setMic: (String?) -> Void) throws -> Bool {
        guard draft != initial else { return false }
        guard idle else { throw SettingsError.busy }
        guard draft.mic == initial.mic || currentMic == initial.mic else { throw SettingsError.conflict }
        try file.check()
        var json = file.json
        var changed = false
        func put(_ group: String?, _ key: String, _ value: Any?) {
            changed = true
            if let group {
                var object = json[group] as? [String: Any] ?? [:]
                object[key] = value
                json[group] = object
            } else {
                json[key] = value
            }
        }
        func update<T: Equatable>(_ group: String?, _ key: String, _ field: KeyPath<SettingsValues, T>) {
            let value = draft[keyPath: field]
            if value != initial[keyPath: field] {
                put(group, key, (value as? String) == "" ? nil : value)
            }
        }
        for (key, path, old) in [("recordings_dir", draft.recordings, initial.recordings),
                                 ("notes_dir", draft.notes, initial.notes)] where path != old || draft.bookmarks[key] != nil {
            guard path.isEmpty || ((path.hasPrefix("/") || path.hasPrefix("~/")) && !path.contains("\0")) else {
                throw SettingsError.folder
            }
            if sandboxed {
                guard path.isEmpty || draft.bookmarks[key] != nil else { throw SettingsError.bookmark }
                put("mac_bookmarks", key, path.isEmpty ? nil : draft.bookmarks[key])
            }
            put(nil, key, path.isEmpty ? nil : path)
        }
        update(nil, "mic_voice_processing", \.voice)
        update(nil, "meeting_detect", \.detection)
        update("transcription", "enabled", \.transcribe)
        update("transcription", "engine", \.engine)
        update("transcription", "streaming", \.stream)
        if draft.language != initial.language {
            if let problem = Self.problem(language: draft.language) { throw problem }
            update("transcription", "language", \.language)
        }
        if draft.terms != initial.terms {
            if let problem = Self.problem(terms: draft.terms) { throw problem }
            put("transcription", "key_terms", Self.terms(draft.terms))
        }
        update("summary", "enabled", \.summarize)
        update("summary", "provider", \.provider)
        if draft.model != initial.model, let problem = Self.problem(model: draft.model) { throw problem }
        update("summary", "model", \.model)
        update("summary", "prompt", \.prompt)
        update("dictation", "enabled", \.dictate)
        update("dictation", "hotkey", \.hotkey)
        if draft.hook.changed {
            if let problem = Self.problem(hook: draft.hook.value) { throw problem }
            put(nil, "on_stop", draft.hook.clear ? nil : draft.hook.value)
        }
        try validateCredentials(draft)
        try validateSync(draft)
        update("library", "enabled", \.sync)
        update("library", "base_url", \.endpoint)
        var staged: [Credential: UUID] = [:]
        var retired: [Credential: UUID] = [:]
        do {
            for (key, edit) in draft.credentials where edit.changed {
                if key.fileValue(in: json) != nil { put(key.group, key.rawValue, nil) }
                if let old = key.reference(in: json) {
                    retired[key] = old
                    put("mac_keychain", key.rawValue, nil)
                }
                if !edit.clear {
                    let id = UUID()
                    do { try vault.add(edit.value, id: id, for: key.rawValue) }
                    catch { throw SettingsError.keychain }
                    staged[key] = id
                    put("mac_keychain", key.rawValue, id.uuidString)
                }
            }
            if changed { try file.write(json) }
        } catch {
            for (key, id) in staged { try? vault.remove(id, for: key.rawValue) }
            throw error
        }
        if draft.mic != initial.mic { setMic(draft.mic) }
        var cleanupFailed = false
        for (key, id) in retired {
            do { try vault.remove(id, for: key.rawValue) } catch { cleanupFailed = true }
        }
        return cleanupFailed
    }

    private static func valid(_ string: String) -> Bool {
        string.utf8.allSatisfy { (33...126).contains($0) }
    }

    // The same checks Save applies, so Settings can show them as you type.

    static func terms(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func problem(terms text: String) -> SettingsError? {
        let list = terms(text)
        return list.count <= 100 && list.allSatisfy({ $0.count <= 50 }) ? nil : .terms
    }

    static func problem(language: String) -> SettingsError? {
        language.range(of: #"^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*$"#, options: .regularExpression) == nil ? .language : nil
    }

    static func problem(model: String) -> SettingsError? {
        valid(model) ? nil : .model
    }

    static func problem(endpoint: String) -> SettingsError? {
        endpoint.isEmpty || LibraryConfig.validURL(endpoint) != nil ? nil : .endpoint
    }

    static func problem(hook: String) -> SettingsError? {
        hook.contains(where: { $0.isNewline || $0 == "\0" }) ? .hook : nil
    }

    private func validateCredentials(_ draft: SettingsValues) throws {
        var candidates = draft.credentials.compactMapValues { $0.clear || $0.value.isEmpty ? nil : $0.value }
        let token = Credential.device_token
        if draft.sync && (!initial.sync || draft.endpoint != initial.endpoint || candidates[token] != nil) {
            if let override = token.override(in: environment), !override.isEmpty {
                try validateRole(override, for: token, draft: draft)
            }
            if draft.credentials[token]?.changed != true {
                candidates[token] = token.resolve(in: file.json, environment: [:], store: vault)
            }
        }
        for (key, value) in candidates {
            guard Self.valid(value) else { throw SettingsError.credential }
            try validateRole(value, for: key, draft: draft)
        }
    }

    private func validateRole(_ value: String, for key: Credential, draft: SettingsValues) throws {
        guard key.accepts(value) else { throw SettingsError.credentialRole }
        for other in Credential.allCases where other != key {
            let stored = other.resolve(in: file.json, environment: [:], store: vault)
            if has(other) && stored == nil { throw SettingsError.unavailable }
            if value == stored || value == other.override(in: environment) || value == draft.credentials[other]?.value {
                throw SettingsError.credentialRole
            }
        }
    }

    private func validateSync(_ draft: SettingsValues) throws {
        let key = Credential.device_token
        let edit = draft.credentials[key] ?? SecretEdit()
        let override = key.override(in: environment)
        guard draft.sync != initial.sync || draft.endpoint != initial.endpoint || edit.changed else { return }
        if draft.endpoint != initial.endpoint {
            guard override == nil else { throw SettingsError.override }
            if has(key) && !edit.clear {
                guard !edit.value.isEmpty,
                      let old = key.resolve(in: file.json, environment: [:], store: vault),
                      old != edit.value else { throw SettingsError.destination }
            }
        }
        if draft.sync || !draft.endpoint.isEmpty {
            guard LibraryConfig.validURL(draft.endpoint) != nil else { throw SettingsError.endpoint }
        }
        if draft.sync {
            let token = override ?? (edit.changed ? (edit.clear ? nil : edit.value)
                : key.resolve(in: file.json, environment: [:], store: vault))
            guard let token, !token.isEmpty, Self.valid(token) else { throw SettingsError.token }
        }
    }
}
