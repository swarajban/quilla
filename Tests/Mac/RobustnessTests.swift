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

@Test func quitWaitsForTheHandOverThenAsksAboutNotesInProgress() {
    #expect(QuitStep.next(handOverInFlight: false, processing: false) == .quit)
    #expect(QuitStep.next(handOverInFlight: true, processing: false) == .finishHandOver)
    #expect(QuitStep.next(handOverInFlight: true, processing: true) == .finishHandOver)
    #expect(QuitStep.next(handOverInFlight: false, processing: true) == .askAboutNotesInProgress)
}
