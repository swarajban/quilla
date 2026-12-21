import Foundation

enum SettingsError: String, Error {
    case malformed = "The configuration is malformed. Repair it outside Quilla, then reopen Settings."
    case file = "Can’t access the configuration safely. Check its permissions and try again."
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
        self.mic = mic
        func group(_ key: String) throws -> [String: Any] {
            guard let value = json[key] else { return [:] }
            guard let object = value as? [String: Any] else { throw SettingsError.malformed }
            return object
        }
        func read<T>(_ dict: [String: Any], _ key: String, _ fallback: T) throws -> T {
            guard let value = dict[key] else { return fallback }
            guard let result = value as? T else { throw SettingsError.malformed }
            if T.self == Bool.self && CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() {
                throw SettingsError.malformed
            }
            return result
        }
        let speech = try group("transcription")
        let summary = try group("summary")
        let library = try group("library")
        let dictation = try group("dictation")
        let references = try group("mac_keychain")
        _ = try group("mac_bookmarks")
        for credential in Credential.allCases {
            _ = try read(group(credential.group), credential.rawValue, "")
            if references[credential.rawValue] != nil && credential.reference(in: json) == nil {
                throw SettingsError.malformed
            }
        }
        recordings = try read(json, "recordings_dir", "")
        notes = try read(json, "notes_dir", "")
        voice = try read(json, "mic_voice_processing", voice)
        detection = try read(json, "meeting_detect", detection)
        transcribe = try read(speech, "enabled", transcribe)
        engine = try read(speech, "engine", engine)
        language = try read(speech, "language", language)
        stream = try read(speech, "streaming", stream)
        terms = try read(speech, "key_terms", [String]()).joined(separator: "\n")
        summarize = try read(summary, "enabled", summarize)
        provider = try read(summary, "provider", provider)
        model = try read(summary, "model", "")
        prompt = try read(summary, "prompt", "")
        sync = try read(library, "enabled", sync)
        let url = try read(library, "base_url", "")
        endpoint = LibraryConfig.validURL(url) == nil ? "" : url
        dictate = try read(dictation, "enabled", dictate)
        hotkey = try read(dictation, "hotkey", hotkey)
        _ = try read(json, "on_stop", "")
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

    var hasHook: Bool { !(file.json["on_stop"] as? String ?? "").isEmpty }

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
            guard draft.language.range(of: #"^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*$"#, options: .regularExpression) != nil
                else { throw SettingsError.language }
            update("transcription", "language", \.language)
        }
        if draft.terms != initial.terms {
            let terms = draft.terms.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard terms.count <= 100, terms.allSatisfy({ $0.count <= 50 }) else { throw SettingsError.terms }
            put("transcription", "key_terms", terms)
        }
        update("summary", "enabled", \.summarize)
        update("summary", "provider", \.provider)
        if draft.model != initial.model && !Self.valid(draft.model) { throw SettingsError.model }
        update("summary", "model", \.model)
        update("summary", "prompt", \.prompt)
        update("dictation", "enabled", \.dictate)
        update("dictation", "hotkey", \.hotkey)
        if draft.hook.changed {
            guard !draft.hook.value.contains(where: { $0.isNewline || $0 == "\0" }) else { throw SettingsError.hook }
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
