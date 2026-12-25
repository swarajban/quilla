import Foundation

/// When a streaming recording has gone silent on both tracks: first a quiet
/// hint, then a visible countdown, then the stop. The countdown gives time to
/// say "keep recording", and silence alone never stops a recording while a
/// meeting app still holds the microphone or after the user chose to keep it.
struct SilenceWatch: Equatable, Sendable {
    static let quietAfter: TimeInterval = 15
    static let warnAfter: TimeInterval = 240
    static let stopAfter: TimeInterval = 300

    enum State: Equatable, Sendable {
        case speaking
        case quiet
        /// Stopping in this many seconds unless someone speaks or it is kept.
        case stopping(in: Int)
        case stop
    }

    /// The user chose to keep this recording going through silence.
    var kept = false

    func state(silentFor seconds: TimeInterval, meetingAppOnMicrophone: Bool) -> State {
        if seconds < Self.quietAfter { return .speaking }
        if kept || meetingAppOnMicrophone || seconds < Self.warnAfter { return .quiet }
        if seconds < Self.stopAfter { return .stopping(in: Int((Self.stopAfter - seconds).rounded(.up))) }
        return .stop
    }
}

/// What Quit must wait for, in order. Audio is already safe once the
/// recording is stopped; the hand-over (draining live transcription and
/// queueing the meeting) is short and always awaited; a meeting still being
/// written up is the user's call.
enum QuitStep: Equatable, Sendable {
    case finishHandOver
    case askAboutNotesInProgress
    case quit

    static func next(handOverInFlight: Bool, processing: Bool) -> QuitStep {
        if handOverInFlight { return .finishHandOver }
        return processing ? .askAboutNotesInProgress : .quit
    }
}
