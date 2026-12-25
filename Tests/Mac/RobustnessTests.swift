import Foundation
import Testing
@testable import quill

/// Feeds a watch one check a second, as the app does.
private struct Meeting {
    var watch = SilenceWatch()
    var clock: TimeInterval = 0
    var silent: TimeInterval = 0
    var call = false
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    mutating func tick(_ seconds: TimeInterval = 1) -> SilenceWatch.State {
        clock += seconds
        silent += seconds
        return watch.observe(silentFor: silent, meetingAppOnMicrophone: call, now: start.addingTimeInterval(clock))
    }

    mutating func pass(_ seconds: Int) -> SilenceWatch.State {
        var state = SilenceWatch.State.speaking
        for _ in 0..<seconds { state = tick() }
        return state
    }
}

@Test func silenceWarnsForAFullMinuteBeforeItStops() {
    var meeting = Meeting()
    #expect(meeting.pass(14) == .speaking)
    #expect(meeting.tick() == .quiet)
    #expect(meeting.pass(224) == .quiet)
    #expect(meeting.tick() == .stopping(in: 60))
    #expect(meeting.tick() == .stopping(in: 59))
    #expect(meeting.pass(58) == .stopping(in: 1))
    #expect(meeting.tick() == .stop)
    // Someone speaks during the countdown: everything starts over.
    var saved = Meeting()
    _ = saved.pass(270)
    saved.silent = 0
    #expect(saved.tick() == .speaking)
    #expect(saved.pass(238) == .quiet)
    #expect(saved.tick() == .stopping(in: 60))
}

@Test func silenceNeverStopsACallThatIsStillConnectedOrARecordingThatWasKept() {
    var meeting = Meeting()
    meeting.call = true
    #expect(meeting.pass(14) == .speaking)
    #expect(meeting.pass(4000) == .quiet)
    // The call ends after a long silence: the countdown still runs in full.
    meeting.call = false
    #expect(meeting.tick() == .stopping(in: 60))
    #expect(meeting.pass(30) == .stopping(in: 30))
    // The call's microphone comes back: the countdown is withdrawn, and a later one is whole again.
    meeting.call = true
    #expect(meeting.tick() == .quiet)
    meeting.call = false
    #expect(meeting.tick() == .stopping(in: 60))

    var kept = Meeting()
    #expect(kept.pass(250) == .stopping(in: 50))
    kept.watch.kept = true
    #expect(kept.tick() == .quiet)
    #expect(kept.pass(4000) == .quiet)
    kept.silent = 0
    #expect(kept.tick() == .speaking)
}

@Test func missingBuffersDoNotEraseQuietAudioOrAdvanceTheCountdown() {
    var meeting = Meeting()
    #expect(meeting.pass(260) == .stopping(in: 40))
    meeting.clock += 600
    #expect(meeting.tick(0) == .stopping(in: 40))
    for _ in 0..<600 {
        meeting.clock += 1
        #expect(meeting.tick(0) == .stopping(in: 40))
    }
    #expect(meeting.pass(40) == .stop)
}

@Test func sleepIsNotSilence() {
    var meeting = Meeting()
    #expect(meeting.pass(10) == .speaking)
    // The lid closes for ten minutes: the first check after waking sees 610 s
    // on the wall clock, but only ten of them were heard.
    #expect(meeting.tick(600) == .speaking)
    #expect(meeting.pass(4) == .speaking)
    #expect(meeting.tick() == .quiet)
    #expect(meeting.pass(224) == .quiet)
    #expect(meeting.tick() == .stopping(in: 60))
    #expect(meeting.pass(59) == .stopping(in: 1))
    #expect(meeting.tick() == .stop)

    // Asleep in the middle of the countdown: it resumes where it was.
    var counting = Meeting()
    #expect(counting.pass(260) == .stopping(in: 40))
    #expect(counting.tick(900) == .stopping(in: 40))
    #expect(counting.tick() == .stopping(in: 39))

    // Someone speaks just before the lid closes; the sleep still does not count.
    var spoke = Meeting()
    _ = spoke.pass(200)
    spoke.silent = 0
    #expect(spoke.tick() == .speaking)
    #expect(spoke.tick(400) == .speaking)
    #expect(spoke.pass(13) == .speaking)
    #expect(spoke.tick() == .quiet)
}

@Test func quitWaitsForTheHandOverThenAsksAboutNotesInProgress() {
    #expect(QuitStep.next(handOverInFlight: false, processing: false) == .quit)
    #expect(QuitStep.next(handOverInFlight: true, processing: false) == .finishHandOver)
    #expect(QuitStep.next(handOverInFlight: true, processing: true) == .finishHandOver)
    #expect(QuitStep.next(handOverInFlight: false, processing: true) == .askAboutNotesInProgress)
}
