import Foundation
import Testing
@testable import quill

@Test func menuBarSaysWhichStateTheRecorderIsIn() {
    var status = RecorderStatus()
    #expect(status.barTitle.isEmpty && status.headline == "Ready to record" && status.toggleTitle == "Start recording…")
    #expect(status.canToggle && !status.isRecording && status.streamLine == nil && status.pipelineLine == nil)
    #expect(status.spoken == "Quilla, ready to record")

    status.phase = .starting
    #expect(status.barTitle == "Starting…" && !status.canToggle && status.toggleTitle == "Starting recording…")

    status.phase = .recording(seconds: 754)
    status.stream = "live"
    #expect(status.barTitle == "12:34" && status.headline == "Recording · 12:34" && status.toggleTitle == "Stop recording")
    #expect(status.isRecording && status.canToggle && status.streamLine == "Transcribing live")
    #expect(status.spoken == "Quilla, recording, 12 minutes")
    status.showsElapsed = false
    #expect(status.barTitle.isEmpty && status.headline == "Recording · 12:34")
    status.showsElapsed = true
    status.stream = "reconnecting…"
    #expect(status.streamLine == "Live transcript reconnecting · audio is still recording")
    status.quiet = true
    #expect(status.streamLine == "Quiet for a while")
    #expect(status.spoken == "Quilla, recording, 12 minutes, quiet for a while")
    status.stopsIn = 45
    #expect(status.streamLine == "No sound for a while · stopping in 0:45")
    #expect(status.spoken == "Quilla, recording, 12 minutes, about to stop because of silence")
    status.stream = nil
    status.quiet = false
    status.stopsIn = nil
    #expect(status.streamLine == nil)

    status.pipeline = .transcribing("Studio sync", queued: 1)
    #expect(status.barTitle == "12:34" && status.pipelineLine == "Transcribing Studio sync · 1 waiting")
    #expect(status.spoken == "Quilla, recording, 12 minutes, writing notes")

    status.phase = .finishing
    #expect(status.barTitle == "Saving…" && status.headline == "Saving the recording…" && status.streamLine == nil)

    status.phase = .idle
    #expect(status.barTitle == "…" && status.isProcessing && status.spoken == "Quilla, writing notes")
    status.pipeline = .writingNotes("Studio sync")
    #expect(status.barTitle == "…" && status.pipelineLine == "Writing notes for Studio sync")
    status.pipeline = .failed("Studio sync")
    #expect(status.barTitle.isEmpty && !status.isProcessing && status.pipelineLine == "Transcription failed · Studio sync")

    status = RecorderStatus(phase: .unavailable)
    #expect(!status.canToggle && status.barTitle.isEmpty && status.headline.hasPrefix("Can’t record"))
    #expect(RecorderStatus.clock(0) == "0:00" && RecorderStatus.clock(3599) == "59:59" && RecorderStatus.clock(3661) == "1:01:01")
}

@Test func levelsRiseAtOnceAndFallGradually() {
    let level = AudioLevel()
    #expect(level.take() == 0)
    for value: Float in [0.1, 0.5, 0.25, -1, .nan, .infinity] { level.note(peak: value) }
    #expect(level.take() == 0.5 && level.take() == 0)
    level.note(peak: 3)
    #expect(level.take() == 1)

    #expect(LevelMeter.fraction(peak: 0) == 0 && LevelMeter.fraction(peak: 1) == 1)
    #expect(LevelMeter.fraction(peak: 0.001) < 0.01)
    #expect((0.6...0.7).contains(LevelMeter.fraction(peak: 0.1)))
    var meter = LevelMeter()
    meter.update(peak: 0.5)
    let loud = meter.value
    #expect(loud > 0.8)
    meter.update(peak: 0)
    #expect(meter.value < loud && meter.value > loud - 0.2)
    for _ in 0..<10 { meter.update(peak: 0) }
    #expect(meter.value == 0)
}
