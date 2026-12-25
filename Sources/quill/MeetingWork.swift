import Foundation

/// What the engine could do for one existing meeting if the user asked.
/// Reading a state never changes anything; acting on it is always an explicit
/// call for that one meeting (`TranscriptionCoordinator.request(_:for:)`).
enum MeetingWork {
    /// What the user can ask for on one meeting.
    enum Action: Sendable {
        /// Transcribe audio that has no transcript yet, or retry after a failure.
        case transcribe
        case summarize(template: String?, plan: SummaryRegeneration.Plan)
    }

    struct SummaryRefused: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    enum State: Equatable, Sendable {
        /// A capture started here and never finished cleanly.
        case interrupted
        /// No usable meta.json: not a meeting the engine can process.
        case unreadable
        /// Recorded with transcription off. Its audio stays local.
        case recordOnly
        /// A transcript for the current recording exists.
        case transcribed
        /// Audio without a transcript. With no blocker, `request` accepts it.
        case untranscribed(Blocker?)
    }

    enum Blocker: Equatable, Sendable {
        /// Transcription is turned off in Settings.
        case transcriptionOff
        /// The meeting is pinned to a different engine than the one configured.
        case engine(recorded: TranscriptionPolicy)
        /// meta.json lists no audio, or a listed track is missing.
        case missingAudio
        /// Recorded before meetings were pinned to an engine, or recovered
        /// locally: needs the person's confirmation first. Show `ask.message`
        /// and call `MeetingPolicy.grant(ask)` when they agree.
        case consent(MeetingPolicy.Ask)
    }

    struct Refused: Error, Equatable, LocalizedError {
        let state: State

        var errorDescription: String? {
            switch state {
            case .interrupted: "This recording was interrupted and has no finished audio to transcribe."
            case .unreadable: "Quilla can’t read this meeting’s details."
            case .recordOnly: "This meeting was recorded with transcription off, so its audio stays on this Mac."
            case .transcribed: "This meeting already has a transcript."
            case .untranscribed(.transcriptionOff): "Transcription is off. Turn it on in Settings, then try again."
            case .untranscribed(.engine(let recorded)):
                "This meeting was recorded for \(MeetingWork.name(recorded)). Switch transcription back to it in Settings, then try again."
            case .untranscribed(.missingAudio): "The audio for this meeting is missing from its folder."
            case .untranscribed(.consent(let ask)): "This needs your confirmation first. \(ask.message)"
            case .untranscribed(nil): nil
            }
        }
    }

    static func name(_ policy: TranscriptionPolicy) -> String {
        switch policy {
        case .xai: "xAI cloud transcription"
        case .parakeet: "on-device transcription"
        case .recordOnly: "recording only"
        }
    }

    static func state(of dir: URL, policy: TranscriptionPolicy = .current) -> State {
        guard !ActiveCaptures.contains(dir), CaptureMarker.state(in: dir) == .clear else { return .interrupted }
        guard let meta = try? SessionMeta.read(from: dir) else { return .unreadable }
        if meta.policy == .recordOnly { return .recordOnly }
        if meta.isPublished(in: dir) { return .transcribed }
        if policy == .recordOnly { return .untranscribed(.transcriptionOff) }
        let decision = MeetingPolicy.decide(.audio, for: dir, provider: policy.rawValue)
        switch decision {
        case .refused(.pinned(let other)):
            return .untranscribed(.engine(recorded: TranscriptionPolicy(rawValue: other) ?? .recordOnly))
        case .refused(.recordOnly): return .recordOnly
        case .refused(.interrupted), .refused(.recording): return .interrupted
        case .refused: return .unreadable
        case .allowed, .needsConsent: break
        }
        let files = meta.tracks.map(\.file).filter { !meta.emptyTracks.contains($0) }
        let present = files.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
        guard !present.isEmpty, meta.recovered || present.count == files.count else { return .untranscribed(.missingAudio) }
        if case .needsConsent(let ask) = decision { return .untranscribed(.consent(ask)) }
        return .untranscribed(nil)
    }
}
