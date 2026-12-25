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

    /// The recording revision in meta.json, which says whether a summary is current.
    static func revision(in dir: URL) -> UUID? {
        (object("meta.json", in: dir)?["recordingRevision"] as? String).flatMap(UUID.init(uuidString:))
    }
}

extension SummaryDestination {
    var askName: String { self == .disabled ? "no provider" : MeetingPolicy.name(rawValue) }
}

extension MeetingPolicy.Refusal {
    /// A few words for a count, as in "2 recorded with transcription off".
    var counted: String {
        switch self {
        case .recording: "being recorded now"
        case .interrupted: "interrupted"
        case .unreadable: "with unreadable settings"
        case .recordOnly: "recorded with transcription off"
        case .summariesOff: "recorded with summaries off"
        case .pinned(let provider): "recorded for \(MeetingPolicy.name(provider))"
        }
    }
}

/// Where a question would go right now, from Settings. Ask has no provider
/// of its own: it is the summary provider or nothing. Whether a meeting's
/// text may go there is `MeetingPolicy`'s decision, never Ask's.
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
