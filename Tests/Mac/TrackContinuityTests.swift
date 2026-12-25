import AVFoundation
import Foundation
import Testing
@testable import quill

@Test func stalledCaptureRestartsWithGrowingPausesWarnsOnceAndNeedsSteadyAudioToRecover() {
    var watch = CaptureLiveness()
    var frames = 0
    var clock = 0
    var restarts = [Int]()
    var warnings = [Int]()
    var recoveries = [Int]()
    func tick(advance: Bool) {
        clock += 2
        if advance { frames += 96_000 }
        switch watch.sample(frames: frames, elapsed: 2) {
        case .none: break
        case .restart: restarts.append(clock)
        case .restartAndWarn: restarts.append(clock); warnings.append(clock)
        case .recovered: recoveries.append(clock)
        }
    }
    // Audio flowing, then the device goes away for five minutes.
    for _ in 0..<3 { tick(advance: true) }
    for _ in 0..<150 { tick(advance: false) }
    // First restart after 4 s of silence, then 6, 12, 24, 48 and 60 s apart.
    #expect(restarts == [10, 16, 28, 52, 100, 160, 220, 280])
    #expect(warnings == [16] && recoveries.isEmpty)
    // It comes back: trusted only after thirty steady seconds, reported once.
    for _ in 0..<20 { tick(advance: true) }
    #expect(recoveries == [336] && watch.attempts == 0 && !watch.warned)
    #expect(restarts.count == 8)

    // An hour without any input device: about sixty rebuilds and one warning.
    var dead = CaptureLiveness()
    var rebuilds = 0, warned = 0
    for _ in 0..<1_800 {
        switch dead.sample(frames: 0, elapsed: 2) {
        case .restart: rebuilds += 1
        case .restartAndWarn: rebuilds += 1; warned += 1
        default: break
        }
    }
    #expect(rebuilds <= 64 && rebuilds >= 55 && warned == 1)

    // A device that delivers one buffer after every restart and then stops is
    // not working: the pauses still grow and the person is still told.
    var flapping = CaptureLiveness()
    var count = 0, flapRestarts = 0, flapWarnings = 0
    for second in stride(from: 2, through: 600, by: 2) {
        let action = flapping.sample(frames: count, elapsed: 2)
        if action == .restart || action == .restartAndWarn {
            flapRestarts += 1
            count += 4_096
        }
        if action == .restartAndWarn { flapWarnings += 1 }
        _ = second
    }
    #expect(flapWarnings == 1 && flapRestarts <= 20)

    // A restart made on a configuration change counts as an attempt and gets
    // its own grace period; a brief stall that recovers never warns.
    var quick = CaptureLiveness()
    #expect(quick.sample(frames: 10, elapsed: 2) == .none)
    let firstChange = quick.restartForRouteChange()
    let repeatedChange = quick.restartForRouteChange()
    #expect(firstChange && !repeatedChange)
    #expect(quick.sample(frames: 10, elapsed: 2) == .none)
    #expect(quick.sample(frames: 10, elapsed: 2) == .none)
    #expect(quick.sample(frames: 10, elapsed: 2) == .restart)
    #expect(quick.sample(frames: 20, elapsed: 2) == .none && !quick.warned)
}

@Test func restartedTrackIsPaddedForTheTimeTheMacWasAwakeWithoutAudio() {
    func pad(_ elapsed: Double, written: Int, incoming: Int = 4_096, rate: Double = 48_000) -> Int {
        TrackGap.silentFrames(elapsed: elapsed, framesWritten: written, incoming: incoming, sampleRate: rate)
    }
    // 60 s in, the device switch cost 2.5 s.
    #expect(pad(62.5 + 4_096 / 48_000, written: 60 * 48_000) == 120_000)
    // A USB microphone unplugged for ten minutes while the Mac stayed awake.
    #expect(pad(660, written: 60 * 48_000, incoming: 0) == 0)
    // Jitter, a track that is already ahead, and nonsense inputs add nothing.
    #expect(pad(60.1, written: 60 * 48_000) == 0)
    #expect(pad(59, written: 60 * 48_000) == 0)
    #expect(pad(.infinity, written: 0) == 0 && pad(-5, written: 0) == 0 && pad(10, written: 0, rate: 0) == 0)
    #expect(pad(3 * 3600, written: 60 * 48_000) == 0)
}

@Test func resamplerKeepsLengthLevelAndContinuityAcrossUnevenBuffers() {
    func run(from: Double, to: Double, seconds: Double = 2, tone: Double = 440) -> (output: [Float], input: Int) {
        var resampler = MonoResampler(from: from, to: to)
        var output = [Float]()
        var produced = 0
        let total = Int(from * seconds)
        var sizes = [4_096, 1, 511, 4_800, 37, 2_048].makeIterator()
        while produced < total {
            let size = min(sizes.next() ?? 4_096, total - produced)
            let chunk = (0..<size).map { Float(sin(2 * Double.pi * tone * Double(produced + $0) / from)) * 0.5 }
            chunk.withUnsafeBufferPointer { resampler.process($0, into: &output) }
            produced += size
        }
        return (output, total)
    }
    for (from, to) in [(16_000.0, 48_000.0), (24_000, 48_000), (44_100, 48_000), (48_000, 16_000), (48_000, 24_000), (48_000, 44_100), (48_000, 48_000)] {
        let (output, input) = run(from: from, to: to)
        let expected = Double(input) * to / from
        // Interpolating up waits for the next input sample: at most one
        // input sample's worth of output is still to come.
        #expect(abs(Double(output.count) - expected) <= max(2, to / from + 1), "\(from) → \(to): \(output.count) frames")
        // A 440 Hz tone at half scale keeps its level and never jumps by more
        // than a tone of that pitch can between two samples.
        let peak = output.map(abs).max() ?? 0
        #expect(peak > 0.45 && peak <= 0.5001, "\(from) → \(to): peak \(peak)")
        let limit = Float(2 * Double.pi * 440 / to * 0.5 * 1.6)
        let jump = zip(output, output.dropFirst()).map { abs($0 - $1) }.max() ?? 0
        #expect(jump <= limit, "\(from) → \(to): jump \(jump) > \(limit)")
        let mean = output.reduce(0, +) / Float(output.count)
        #expect(abs(mean) < 0.01)
    }
    var idle = MonoResampler(from: 16_000, to: 48_000)
    var nothing = [Float]()
    [Float]().withUnsafeBufferPointer { idle.process($0, into: &nothing) }
    #expect(nothing.isEmpty && MonoResampler(from: 0, to: 48_000).step == 1)
}

/// Not an assertion about Quilla's code: a measurement, printed into the
/// test log, of whether an AAC track that was never closed can be read back.
/// That is the state a crash leaves, and what Interrupted recordings and
/// recovery depend on. Look for the "UNFINALIZED-TRACK" line in the job log.
@Test func unfinalizedTrackReadbackIsMeasured() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("quilla-probe-\(UUID().uuidString).caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 1]
    let writer = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
    buffer.frameLength = 4_096
    for block in 0..<352 {
        for frame in 0..<4_096 {
            buffer.floatChannelData?[0][frame] = Float(sin(Double(block * 4_096 + frame) * 440 * 2 * Double.pi / 48_000)) * 0.25
        }
        try writer.write(from: buffer)
    }
    // Still open: nothing has finalized the file.
    let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    let seconds: Double
    do {
        let reader = try AVAudioFile(forReading: url)
        seconds = Double(reader.length) / reader.processingFormat.sampleRate
    } catch {
        seconds = -1
    }
    print("UNFINALIZED-TRACK written=30.0s bytesOnDisk=\(bytes) readableSeconds=\(seconds)")
    withExtendedLifetime(writer) {}
}
