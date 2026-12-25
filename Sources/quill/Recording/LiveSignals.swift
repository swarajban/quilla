import Foundation
import Observation

/// What the recording in progress shows beyond its transcript: the level of
/// each track and the silence countdown. The app controller writes it; the
/// live meeting view reads it. There is only ever one recording.
@MainActor @Observable
final class LiveSignals {
    static let shared = LiveSignals()
    var recordOnly = false

    /// The recording's elapsed time as shown everywhere, such as "12:34".
    var elapsed = "0:00"
    /// Meter values, 0…1.
    var microphone: Float = 0
    var system: Float = 0
    /// Seconds until silence stops the recording, while that countdown runs.
    var stopsIn: Int?
    /// Overrules the countdown for this recording.
    @ObservationIgnored var keepRecording: () -> Void = {}

    func reset() {
        (microphone, system, stopsIn, elapsed) = (0, 0, nil, "0:00")
        recordOnly = false
    }
}
