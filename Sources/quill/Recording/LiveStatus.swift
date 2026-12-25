import Foundation

/// What the live transcript is doing, in words a person in a meeting can act
/// on. `stream` is the streaming session's state, nil when this recording
/// has no live transcription at all.
struct LiveStatus: Equatable, Sendable {
    enum Tone: Sendable { case steady, waiting, attention }

    let text: String
    let detail: String?
    let tone: Tone

    init(stream: String?, quiet: Bool) {
        let later = "Audio is still recording. Anything missed is filled in after you stop."
        if quiet {
            (text, detail, tone) = ("Quiet for a while", "Recording stops by itself after five minutes of silence.", .attention)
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
