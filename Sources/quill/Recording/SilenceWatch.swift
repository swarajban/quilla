import Foundation

/// When a streaming recording has gone silent on both tracks: first a quiet
/// hint, then a visible one-minute countdown, then the stop. The countdown
/// always runs in full, so there is time to say "keep recording", and silence
/// alone never stops a recording while a meeting app still holds the
/// microphone or after the user chose to keep it.
struct SilenceWatch: Equatable, Sendable {
    static let quietAfter: TimeInterval = 15
    static let warnAfter: TimeInterval = 240
    static let countdown: TimeInterval = 60

    enum State: Equatable, Sendable {
        case speaking
        case quiet
        /// Stopping in this many seconds unless someone speaks or it is kept.
        case stopping(in: Int)
        case stop
    }

    /// The user chose to keep this recording going through silence.
    var kept = false
    private var checked: Date?
    private var lastSilence: TimeInterval = 0
    /// Part of the current silence during which the Mac was asleep (or the
    /// app was not running its timers). No audio arrived then, so it is not
    /// silence anyone sat through and must not count towards the stop.
    private var away: TimeInterval = 0
    /// How much silence had been heard when the countdown began.
    private var countingFrom: TimeInterval?

    /// Call about once a second with the duration of quiet audio.
    mutating func observe(silentFor seconds: TimeInterval, meetingAppOnMicrophone: Bool, now: Date) -> State {
        if seconds < lastSilence { away = 0 }
        if let checked, now.timeIntervalSince(checked) > 10 {
            away += max(0, seconds - lastSilence)
        }
        checked = now
        lastSilence = seconds
        away = min(away, seconds)
        let heard = seconds - away
        guard heard >= Self.quietAfter else {
            countingFrom = nil
            return .speaking
        }
        guard !kept, !meetingAppOnMicrophone, heard >= Self.warnAfter else {
            countingFrom = nil
            return .quiet
        }
        let from = countingFrom ?? heard
        countingFrom = from
        let left = Self.countdown - (heard - from)
        return left > 0 ? .stopping(in: Int(left.rounded(.up))) : .stop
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
