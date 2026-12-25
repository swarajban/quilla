import Foundation

/// Decides, from a frame counter sampled on a timer, when a capture has
/// stopped delivering audio and should be restarted. The microphone's engine
/// stops itself when the input device or its sample rate changes (AirPods
/// connecting, a dock, sleep) and nothing else reports it: the recording
/// would carry on with only the other side.
struct CaptureLiveness: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none
        /// No audio for `restartAfter` seconds: rebuild the capture.
        case restart
        /// Still nothing after `warnAfter` seconds: rebuild again and tell
        /// the user once.
        case restartAndWarn
        /// Audio is flowing again after a warning.
        case recovered
    }

    /// Seconds without audio before the first restart. Each further attempt
    /// waits twice as long, up to `longestWait`: a device that is gone for an
    /// hour costs about sixty rebuilds, not nine hundred.
    var restartAfter = 3.0
    var longestWait = 60.0
    var warnAfter = 8.0
    /// Audio has to flow this long before the trouble counts as over. A
    /// device that delivers one buffer after every restart is not working.
    var steadyAfter = 30.0
    private var lastFrames = 0
    private var sinceAttempt = 0.0
    private var flowing = 0.0
    private(set) var attempts = 0
    private(set) var stalledFor = 0.0
    private(set) var warned = false

    /// `frames` written so far, sampled `elapsed` seconds after the last call.
    mutating func sample(frames: Int, elapsed: Double) -> Action {
        let elapsed = max(0, elapsed)
        if frames != lastFrames {
            lastFrames = frames
            stalledFor = 0
            sinceAttempt = 0
            flowing += elapsed
            guard attempts > 0 || warned else { return .none }
            guard flowing >= steadyAfter else { return .none }
            defer {
                attempts = 0
                warned = false
            }
            return warned ? .recovered : .none
        }
        flowing = 0
        stalledFor += elapsed
        sinceAttempt += elapsed
        var wait = restartAfter
        for _ in 0..<min(attempts, 10) { wait = min(longestWait, wait * 2) }
        guard sinceAttempt >= wait else { return .none }
        sinceAttempt = 0
        attempts += 1
        if !warned, stalledFor >= warnAfter || attempts >= 3 {
            warned = true
            return .restartAndWarn
        }
        return .restart
    }

    /// A restart was just made for another reason (the engine reported a
    /// device change); it counts as an attempt and gets time to deliver.
    mutating func restartForRouteChange() -> Bool {
        guard attempts == 0 else { return false }
        flowing = 0
        sinceAttempt = 0
        attempts += 1
        return true
    }
}

/// How many silent frames keep a restarted track on the meeting's clock.
/// A track's position is its frame count, so the time lost while the device
/// was away would otherwise pull everything after it earlier than the other
/// track. `elapsed` is measured on a clock that stands still while the Mac
/// sleeps: during sleep both tracks stop together and nothing must be added.
enum TrackGap {
    static let longest = 30.0
    /// Shorter than this is ordinary scheduling jitter.
    static let shortest = 0.25

    static func silentFrames(elapsed: Double, framesWritten: Int, incoming: Int, sampleRate: Double) -> Int {
        guard sampleRate > 0, elapsed.isFinite, elapsed > 0 else { return 0 }
        let missing = elapsed - Double(framesWritten + incoming) / sampleRate
        guard missing >= shortest, missing <= longest else { return 0 }
        return Int((missing * sampleRate).rounded())
    }
}

/// Streaming sample-rate conversion for one mono channel, so a track keeps
/// the rate it started with when the input device changes its own (AirPods
/// switch a 48 kHz session to 16 or 24 kHz). State carries across buffers:
/// no clicks at buffer edges and no drift. Going up is linear interpolation,
/// going down averages each output sample's span of input first, which is
/// ample for speech.
struct MonoResampler: Sendable {
    /// Input samples per output sample.
    let step: Double
    private var position = 0.0
    private var previous: Float = 0
    private var sum: Float = 0
    private var count = 0
    private var phase = 0.0

    init(from input: Double, to output: Double) {
        step = input > 0 && output > 0 ? input / output : 1
    }

    mutating func process(_ input: UnsafeBufferPointer<Float>, into output: inout [Float]) {
        guard !input.isEmpty else { return }
        if step == 1 {
            output.append(contentsOf: input)
        } else if step < 1 {
            // `position` indexes the input; -1 is the previous buffer's last sample.
            while position < Double(input.count - 1) {
                let index = Int(position.rounded(.down))
                let low = index < 0 ? previous : input[index]
                let high = input[index + 1]
                output.append(low + Float(position - Double(index)) * (high - low))
                position += step
            }
            position -= Double(input.count)
            previous = input[input.count - 1]
        } else {
            for sample in input {
                sum += sample
                count += 1
                phase += 1
                if phase >= step {
                    output.append(sum / Float(count))
                    sum = 0
                    count = 0
                    phase -= step
                }
            }
        }
    }
}
