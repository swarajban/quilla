import Foundation
import Synchronization

/// The one rule for whether a meeting's audio or text may reach a provider.
/// Every feature that sends either (transcription, summaries, Ask, recovery)
/// asks here instead of reading a meeting's pins itself.
///
/// 1. A pinned meeting follows its pins exactly. Record-only and
///    summaries-off always refuse; content pinned to one provider never
///    reaches another, and that covers text derived from it.
/// 2. A pin that is present but null, not a string or unknown refuses.
/// 3. An unpinned meeting (recorded before pins existed, or recovered
///    locally) is never processed automatically. One explicit action may send
///    it after a confirmation that names the provider and what is sent; that
///    consent is recorded per meeting, per kind and per provider.
/// 4. Across the library, an unpinned meeting's text is included only with
///    that consent or with the library-wide "include older meetings" consent,
///    which is bound to one provider.
/// 5. The meeting being recorded right now is never a candidate.
enum MeetingPolicy {
    enum Kind: String, Sendable, CaseIterable { case audio, text }

    enum Refusal: Equatable, Sendable, LocalizedError {
        /// Being recorded right now.
        case recording
        /// A capture here never finished cleanly.
        case interrupted
        /// No usable meta.json, or a pin that cannot be read as a known value.
        case unreadable
        /// Recorded with transcription off: nothing leaves this Mac.
        case recordOnly
        /// Recorded with summaries off: its text goes to no provider.
        case summariesOff
        /// Pinned to another provider than the one asked for.
        case pinned(to: String)

        var errorDescription: String? {
            switch self {
            case .recording: "This meeting is still being recorded."
            case .interrupted: "This recording was interrupted and has not been recovered."
            case .unreadable: "Quilla can’t read this meeting’s recording settings, so it stays on this Mac."
            case .recordOnly: "This meeting was recorded with transcription off, so it stays on this Mac."
            case .summariesOff: "This meeting was recorded with summaries off, so its text stays on this Mac."
            case .pinned(let provider):
                "This meeting was recorded for \(MeetingPolicy.name(provider)) and is not sent anywhere else. Switch back to it in Settings to continue."
            }
        }
    }

    /// A confirmation the person has to give before an unpinned meeting's
    /// audio or text goes to `provider`. Show `message` (or your own wording
    /// that names the provider and what is sent), then call `grant`.
    struct Ask: Equatable, Sendable {
        let dir: URL
        let kind: Kind
        let provider: String

        var message: String {
            switch (kind, provider) {
            case (.audio, "parakeet"): "Transcribes this meeting’s audio on this Mac. Nothing is sent."
            case (.audio, _): "Sends this meeting’s audio to \(MeetingPolicy.name(provider)) for transcription."
            case (.text, _): "Sends this meeting’s transcript and notes to \(MeetingPolicy.name(provider))."
            }
        }
    }

    enum Decision: Equatable, Sendable {
        /// Allowed by the meeting's own pin (`pinned`), or by consent the
        /// person already gave for this kind and provider.
        case allowed(pinned: Bool)
        case needsConsent(Ask)
        case refused(Refusal)

        var isAllowed: Bool {
            if case .allowed = self { return true }
            return false
        }
    }

    static func name(_ provider: String) -> String {
        switch provider {
        case "xai": "xAI"
        case "anthropic": "Anthropic"
        case "parakeet": "on-device transcription"
        default: provider
        }
    }

    static let audioProviders: Set<String> = ["xai", "parakeet"]
    static let textProviders: Set<String> = ["xai", "anthropic"]

    /// May this meeting's `kind` go to `provider`? Reads meta.json, the
    /// capture marker and consent.json; writes nothing. With `libraryWide`,
    /// the "include older meetings" consent also counts for unpinned text.
    static func decide(_ kind: Kind, for dir: URL, provider: String, libraryWide: Bool = false) -> Decision {
        if ActiveCaptures.contains(dir) { return .refused(.recording) }
        guard CaptureMarker.state(in: dir) == .clear else { return .refused(.interrupted) }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
              let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .refused(.unreadable)
        }
        // Record-only governs everything, whatever else is or is not pinned.
        var audio: String?
        if let raw = meta["transcription_policy"] {
            guard let value = raw as? String, value == "recordOnly" || audioProviders.contains(value) else {
                return .refused(.unreadable)
            }
            if value == "recordOnly" { return .refused(.recordOnly) }
            audio = value
        }
        let pin: String?
        switch kind {
        case .audio:
            pin = audio
        case .text:
            if let raw = meta["summary_destination"] {
                guard let value = raw as? String, value == "disabled" || textProviders.contains(value) else {
                    return .refused(.unreadable)
                }
                if value == "disabled" { return .refused(.summariesOff) }
                pin = value
            } else {
                pin = nil
            }
        }
        if let pin { return pin == provider ? .allowed(pinned: true) : .refused(.pinned(to: pin)) }
        // Unpinned. An older build that started a batch left its engine in
        // the partial file: that audio stays with that engine.
        if kind == .audio, let started = startedEngine(in: dir), started != provider {
            return .refused(.pinned(to: started))
        }
        if consented(kind, for: dir, provider: provider) { return .allowed(pinned: false) }
        if libraryWide, kind == .text, olderMeetingsProvider == provider { return .allowed(pinned: false) }
        return .needsConsent(Ask(dir: dir, kind: kind, provider: provider))
    }

    private static func startedEngine(in dir: URL) -> String? {
        struct Progress: Decodable { let engine: String }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.partial.json")),
              let progress = try? JSONDecoder().decode(Progress.self, from: data),
              audioProviders.contains(progress.engine) else { return nil }
        return progress.engine
    }

    // MARK: - Consent for one meeting

    static let consentFile = "consent.json"
    private static let gate = Mutex(())

    /// The person confirmed `ask`. Recorded in the meeting's consent.json,
    /// which only ever gains entries; nothing else in the folder changes.
    static func grant(_ ask: Ask) throws {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        try gate.withLock { _ in
            var json = consent(in: ask.dir) ?? [:]
            var kind = json[ask.kind.rawValue] as? [String: Any] ?? [:]
            guard !(kind[ask.provider] is String) else { return }
            kind[ask.provider] = ISO8601DateFormatter().string(from: Date())
            json[ask.kind.rawValue] = kind
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: ask.dir.appendingPathComponent(consentFile), options: .atomic)
        }
    }

    static func consented(_ kind: Kind, for dir: URL, provider: String) -> Bool {
        (consent(in: dir)?[kind.rawValue] as? [String: Any])?[provider] is String
    }

    private static func consent(in dir: URL) -> [String: Any]? {
        let url = dir.appendingPathComponent(consentFile)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? .max) <= 1 << 16,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: - Consent for the whole library

    private static let olderMeetingsKey = "olderMeetingsTextProvider"

    /// The one provider the person allowed to read the text of unpinned
    /// meetings across the library, or nil (the default). Choosing another
    /// provider later means asking again: set it only from that confirmation.
    static var olderMeetingsProvider: String? {
        get { UserDefaults.standard.string(forKey: olderMeetingsKey) }
        set {
            if let newValue { UserDefaults.standard.set(newValue, forKey: olderMeetingsKey) }
            else { UserDefaults.standard.removeObject(forKey: olderMeetingsKey) }
        }
    }
}

/// Folders a recording is being captured into right now, in this process.
/// Nothing else may treat such a folder as a finished or abandoned meeting.
enum ActiveCaptures {
    /// One registration, ended at most once however often `end` is called
    /// (at stop, on a failed start and again when the session goes away), so
    /// a finished session can never unregister a newer one in the same
    /// folder.
    final class Hold: Sendable {
        private let key: String
        private let ended = Atomic(false)

        fileprivate init(key: String) { self.key = key }

        func end() {
            guard !ended.exchange(true, ordering: .relaxed) else { return }
            ActiveCaptures.folders.withLock { folders in
                let count = folders[key, default: 0] - 1
                folders[key] = count > 0 ? count : nil
            }
        }

        deinit { end() }
    }

    private static let folders = Mutex([String: Int]())

    private static func key(_ dir: URL) -> String {
        dir.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func begin(_ dir: URL) -> Hold {
        let key = key(dir)
        folders.withLock { $0[key, default: 0] += 1 }
        return Hold(key: key)
    }

    static func contains(_ dir: URL) -> Bool { folders.withLock { $0[key(dir)] != nil } }
}
