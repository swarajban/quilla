import Foundation
import Testing
@testable import quill

@Test func stalledCaptureRestartsThenWarnsOnceAndReportsRecovery() {
    var watch = CaptureLiveness()
    var frames = 0
    var actions = [CaptureLiveness.Action]()
    func tick(advance: Bool) {
        if advance { frames += 96_000 }
        actions.append(watch.sample(frames: frames, elapsed: 2))
    }
    // Audio flowing, then the device changes and nothing arrives: a restart
    // every four seconds, one warning once eight seconds have passed.
    for _ in 0..<3 { tick(advance: true) }
    for _ in 0..<8 { tick(advance: false) }
    #expect(actions == [.none, .none, .none, .none, .restart, .none, .restartAndWarn, .none, .restart, .none, .restart])
    // It comes back: one recovery, then quiet; a second stall warns again.
    tick(advance: true)
    tick(advance: true)
    #expect(actions.suffix(2) == [.recovered, .none])
    actions = []
    for _ in 0..<4 { tick(advance: false) }
    #expect(actions == [.none, .restart, .none, .restartAndWarn])

    // A restart made on a configuration change gets its own grace period,
    // and a brief stall that recovers never warns.
    var quick = CaptureLiveness()
    #expect(quick.sample(frames: 10, elapsed: 2) == .none)
    #expect(quick.sample(frames: 10, elapsed: 2) == .none)
    quick.restarted()
    #expect(quick.sample(frames: 10, elapsed: 2) == .none)
    #expect(quick.sample(frames: 10, elapsed: 2) == .restart)
    #expect(quick.sample(frames: 20, elapsed: 2) == .none && !quick.warned)
    // Before the first buffer ever arrives the same rule applies.
    var silent = CaptureLiveness()
    #expect((0..<4).map { _ in silent.sample(frames: 0, elapsed: 2) } == [.none, .restart, .none, .restartAndWarn])
}

@Test func restartedTrackIsPaddedOnlyForARealBoundedHole() {
    func pad(_ elapsed: Double, written: Int, incoming: Int = 4_096, rate: Double = 48_000) -> Int {
        TrackGap.silentFrames(elapsed: elapsed, framesWritten: written, incoming: incoming, sampleRate: rate)
    }
    // 60 s in, the device switch cost 2.5 s.
    #expect(pad(62.5 + 4_096 / 48_000, written: 60 * 48_000) == 120_000)
    // Jitter, a track that is already ahead, and nonsense inputs add nothing.
    #expect(pad(60.1, written: 60 * 48_000) == 0)
    #expect(pad(59, written: 60 * 48_000) == 0)
    #expect(pad(.infinity, written: 0) == 0 && pad(-5, written: 0) == 0 && pad(10, written: 0, rate: 0) == 0)
    // Thirty seconds is filled; a lunch-break sleep is not.
    #expect(pad(90, written: 60 * 48_000, incoming: 0) == 30 * 48_000)
    #expect(pad(3_600, written: 60 * 48_000) == 0)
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
