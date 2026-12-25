import Foundation

/// Small, bounded reads of the files Ask looks at in a meeting folder.
/// Symlinks, directories and oversized files read as missing.
enum AskFile {
    static func data(_ name: String, in dir: URL, limit: Int = 1 << 20) -> Data? {
        let url = dir.appendingPathComponent(name)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= limit else { return nil }
        return try? Data(contentsOf: url)
    }

    static func object(_ name: String, in dir: URL) -> [String: Any]? {
        data(name, in: dir).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
}

/// The slice of meta.json that decides whether a meeting's text may be sent
/// to answer a question. Read raw, so a recording that never pinned a text
/// policy stays distinct from one that pinned "disabled".
struct AskMeta: Equatable, Sendable {
    var transcription: String?
    var summary: String?
    var revision: UUID?

    static func read(in dir: URL) -> AskMeta? {
        guard let json = AskFile.object("meta.json", in: dir) else { return nil }
        func pinned(_ key: String) -> String? {
            guard let value = json[key] else { return nil }
            return value as? String ?? ""
        }
        return AskMeta(transcription: pinned("transcription_policy"), summary: pinned("summary_destination"),
                       revision: (json["recordingRevision"] as? String).flatMap(UUID.init(uuidString:)))
    }
}

extension SummaryDestination {
    var askName: String {
        switch self {
        case .xai: "xAI"
        case .anthropic: "Anthropic"
        case .disabled: "no provider"
        }
    }
}

/// Whether one meeting's text may leave this Mac to answer a question. Text
/// goes only to the summary provider configured now, and only when that is
/// also what the recording pinned. Anything unknown fails closed.
enum AskAccess: Equatable, Sendable {
    case allowed
    /// Recorded before Quilla pinned a text policy: the user decides, per meeting.
    case unpinned
    case excluded(Reason)

    enum Reason: Hashable, Sendable {
        case recordOnly
        case summariesOff
        case pinned(to: SummaryDestination)
        case unreadable
    }

    static func decide(_ meta: AskMeta?, provider: SummaryDestination, consent: String? = nil) -> AskAccess {
        guard provider != .disabled, let meta else { return .excluded(.unreadable) }
        if let pinned = meta.transcription {
            guard let policy = TranscriptionPolicy(rawValue: pinned) else { return .excluded(.unreadable) }
            if policy == .recordOnly { return .excluded(.recordOnly) }
        }
        guard let pinned = meta.summary else { return consent == provider.rawValue ? .allowed : .unpinned }
        guard let destination = SummaryDestination(rawValue: pinned) else { return .excluded(.unreadable) }
        if destination == .disabled { return .excluded(.summariesOff) }
        return destination == provider ? .allowed : .excluded(.pinned(to: destination))
    }
}

extension AskAccess.Reason {
    /// Why Ask will not send this meeting's text, in plain words.
    func explanation(provider: SummaryDestination) -> String {
        switch self {
        case .recordOnly:
            "This meeting was recorded with transcription off, so Quilla keeps it on this Mac and never sends its text anywhere."
        case .summariesOff:
            "Summaries were off when this meeting was recorded, so its text stays on this Mac."
        case .pinned(let destination):
            "This meeting was recorded with \(destination.askName) as its summary provider. Quilla only sends a meeting’s text to the provider chosen when it was recorded, and Settings now uses \(provider.askName)."
        case .unreadable:
            "Quilla can’t read this recording’s settings, so its text stays on this Mac."
        }
    }

    /// A few words for a count, as in "2 recorded with transcription off".
    var short: String {
        switch self {
        case .recordOnly: "recorded with transcription off"
        case .summariesOff: "recorded with summaries off"
        case .pinned(let destination): "recorded for \(destination.askName)"
        case .unreadable: "with unreadable settings"
        }
    }
}

/// Where a question would go right now, from Settings. Ask has no provider
/// of its own: it is the summary provider or nothing.
enum AskProviderState: Equatable, Sendable {
    case ready(SummaryDestination, model: String)
    case off
    case missingKey(SummaryDestination)

    var explanation: String? {
        switch self {
        case .ready: nil
        case .off: "Ask sends questions to your summary provider, and summaries are turned off in Settings."
        case .missingKey(let provider): "Ask needs the \(provider.askName) API key that summaries use. Add it in Settings."
        }
    }
}
