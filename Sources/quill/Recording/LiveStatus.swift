import Foundation

/// What the live transcript is doing, in words a person in a meeting can act
/// on. `stream` is the streaming session's state, nil when this recording
/// has no live transcription at all.
struct LiveStatus: Equatable, Sendable {
    enum Tone: Sendable { case steady, waiting, attention }

    let text: String
    let detail: String?
    let tone: Tone

    init(stream: String?, quiet: Bool, stopsIn: Int? = nil, recordOnly: Bool = false) {
        let later = "Audio is still recording. Anything missed is filled in after you stop."
        if recordOnly {
            (text, detail, tone) = ("Recording audio only", "Transcription is off. Your notes stay on this Mac.", .steady)
        } else if let stopsIn {
            (text, detail, tone) = ("Stopping in \(RecorderStatus.clock(stopsIn))", "There has been no sound for a while.", .attention)
        } else if quiet {
            (text, detail, tone) = ("Quiet for a while", "Check your microphone if someone is speaking.", .attention)
        } else {
            switch stream {
            case nil: (text, detail, tone) = ("Recording audio", "The transcript is written after you stop.", .steady)
            case "live": (text, detail, tone) = ("Transcribing live", nil, .steady)
            case "off": (text, detail, tone) = ("Listening", "Words appear here a few seconds after someone speaks.", .waiting)
            case "degraded": (text, detail, tone) = ("Live transcript partly connected", later, .attention)
            default: (text, detail, tone) = ("Reconnecting live transcript", later, .attention)
            }
        }
    }
}
