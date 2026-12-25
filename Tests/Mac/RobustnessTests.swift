import Foundation
import Testing
@testable import quill

@Test func silenceWarnsBeforeItStopsAndCanBeOverruled() {
    let watch = SilenceWatch()
    #expect(watch.state(silentFor: 0, meetingAppOnMicrophone: false) == .speaking)
    #expect(watch.state(silentFor: 14.9, meetingAppOnMicrophone: false) == .speaking)
    #expect(watch.state(silentFor: 15, meetingAppOnMicrophone: false) == .quiet)
    #expect(watch.state(silentFor: 239, meetingAppOnMicrophone: false) == .quiet)
    #expect(watch.state(silentFor: 240, meetingAppOnMicrophone: false) == .stopping(in: 60))
    #expect(watch.state(silentFor: 299.2, meetingAppOnMicrophone: false) == .stopping(in: 1))
    #expect(watch.state(silentFor: 300, meetingAppOnMicrophone: false) == .stop)
    #expect(watch.state(silentFor: 4000, meetingAppOnMicrophone: false) == .stop)
    // A call that is still connected is not over just because it is quiet.
    for seconds: TimeInterval in [15, 240, 300, 4000] {
        #expect(watch.state(silentFor: seconds, meetingAppOnMicrophone: true) == .quiet)
    }
    var kept = watch
    kept.kept = true
    #expect(kept.state(silentFor: 10, meetingAppOnMicrophone: false) == .speaking)
    for seconds: TimeInterval in [15, 240, 300, 4000] {
        #expect(kept.state(silentFor: seconds, meetingAppOnMicrophone: false) == .quiet)
    }
}

@Test func sleepIsNotSilence() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var watch = SilenceWatch()
    var clock: TimeInterval = 0
    var silent: TimeInterval = 0
    func tick(_ seconds: TimeInterval = 1) -> SilenceWatch.State {
        clock += seconds
        silent += seconds
        return watch.observe(silentFor: silent, meetingAppOnMicrophone: false, now: start.addingTimeInterval(clock))
    }
    for _ in 0..<10 { #expect(tick() == .speaking) }
    // The lid closes for ten minutes: the first check after waking sees 610 s
    // on the wall clock, but only ten of them were heard.
    #expect(tick(600) == .speaking)
    for _ in 0..<4 { #expect(tick() == .speaking) }
    #expect(tick() == .quiet)
    for _ in 0..<224 { #expect(tick() == .quiet) }
    #expect(tick() == .stopping(in: 60))
    for _ in 0..<59 { _ = tick() }
    #expect(tick() == .stop)

    // Speech after waking starts a fresh count with nothing carried over.
    silent = 0
    #expect(tick() == .speaking)
    for _ in 0..<14 { _ = tick() }
    #expect(tick() == .quiet)
    // Someone speaks just before the lid closes; the sleep still does not count.
    silent = 0
    #expect(tick() == .speaking)
    #expect(tick(400) == .speaking)
    for _ in 0..<13 { #expect(tick() == .speaking) }
    #expect(tick() == .quiet)
}

@Test func quitWaitsForTheHandOverThenAsksAboutNotesInProgress() {
    #expect(QuitStep.next(handOverInFlight: false, processing: false) == .quit)
    #expect(QuitStep.next(handOverInFlight: true, processing: false) == .finishHandOver)
    #expect(QuitStep.next(handOverInFlight: true, processing: true) == .finishHandOver)
    #expect(QuitStep.next(handOverInFlight: false, processing: true) == .askAboutNotesInProgress)
}
