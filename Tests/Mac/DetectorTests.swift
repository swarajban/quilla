import Foundation
import Testing
@testable import quill

@Test func aMeetingRequiresContinuousUseByTheSameApp() {
    var detector = MeetingDetector()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func poll(_ apps: [String], _ seconds: TimeInterval) -> MeetingDetector.Change {
        detector.observe(apps: apps, idle: true, now: start.addingTimeInterval(seconds))
    }
    #expect(poll(["Dictation"], 0) == .none)
    #expect(poll([], 15) == .none)
    #expect(poll(["Dictation"], 240) == .none)
    #expect(poll(["Voice Memos"], 255) == .none)
    #expect(poll(["Zoom"], 315) == .none)
    #expect(poll(["Zoom"], 330) == .none)
    #expect(poll(["Zoom"], 345) == .ask("Zoom"))
}

@Test func meetingQuestionIsAskedOncePerMeetingAndNeverWhileRecording() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    var detector = MeetingDetector()
    #expect(detector.observe(apps: [], idle: true, now: at(0)) == .none)
    #expect(detector.observe(apps: ["Zoom"], idle: true, now: at(15)) == .none)
    #expect(detector.observe(apps: ["Zoom"], idle: true, now: at(30)) == .none)
    #expect(detector.observe(apps: ["Zoom", "Music"], idle: true, now: at(45)) == .ask("Zoom"))
    #expect(detector.asking == "Zoom")
    #expect(detector.observe(apps: ["Zoom"], idle: true, now: at(60)) == .none)
    // Muting releases the microphone briefly; that is not a new meeting.
    #expect(detector.observe(apps: [], idle: true, now: at(75)) == .none)
    #expect(detector.observe(apps: ["Zoom"], idle: true, now: at(90)) == .none)
    // Unanswered, the question goes away after two minutes and is not repeated.
    #expect(detector.observe(apps: ["Zoom"], idle: true, now: at(170)) == .withdraw)
    #expect(detector.asking == nil)
    #expect(detector.observe(apps: ["Zoom"], idle: true, now: at(600)) == .none)
    // Five quiet minutes end the meeting; the next one is asked about again.
    #expect(detector.observe(apps: [], idle: true, now: at(700)) == .none)
    #expect(detector.observe(apps: [], idle: true, now: at(999)) == .none)
    #expect(detector.observe(apps: [], idle: true, now: at(1000)) == .none)
    #expect(detector.observe(apps: ["Teams"], idle: true, now: at(1010)) == .none)
    #expect(detector.observe(apps: ["Teams"], idle: true, now: at(1040)) == .ask("Teams"))

    #expect(detector.dismiss() == .withdraw)
    #expect(detector.dismiss() == .none)
    #expect(detector.observe(apps: ["Teams"], idle: true, now: at(1100)) == .none)

    var recording = MeetingDetector()
    #expect(recording.observe(apps: ["Zoom"], idle: false, now: at(0)) == .none)
    #expect(recording.observe(apps: ["Zoom"], idle: false, now: at(400)) == .none)
    #expect(recording.recordingStarted() == .none)
    // Stopping while the call goes on does not prompt to record it again.
    #expect(recording.observe(apps: ["Zoom"], idle: true, now: at(500)) == .none)
    #expect(recording.observe(apps: ["Zoom"], idle: true, now: at(900)) == .none)

    // The recording began before the call was joined; stopping still does not ask.
    var late = MeetingDetector()
    _ = late.recordingStarted()
    _ = late.observe(apps: [], idle: false, now: at(0))
    #expect(late.observe(apps: [], idle: false, now: at(300)) == .none)
    #expect(late.observe(apps: ["Zoom"], idle: false, now: at(600)) == .none)
    #expect(late.observe(apps: ["Zoom"], idle: true, now: at(700)) == .none)
    #expect(late.observe(apps: ["Zoom"], idle: true, now: at(800)) == .none)

    var answered = MeetingDetector()
    _ = answered.observe(apps: ["Zoom"], idle: true, now: at(0))
    #expect(answered.observe(apps: ["Zoom"], idle: true, now: at(30)) == .ask("Zoom"))
    #expect(answered.recordingStarted() == .withdraw)
    #expect(answered.observe(apps: ["Zoom"], idle: false, now: at(200)) == .none)

    var gone = MeetingDetector()
    _ = gone.observe(apps: ["Zoom"], idle: true, now: at(0))
    #expect(gone.observe(apps: ["Zoom"], idle: true, now: at(30)) == .ask("Zoom"))
    #expect(gone.observe(apps: [], idle: true, now: at(40)) == .none)
    #expect(gone.observe(apps: [], idle: true, now: at(160)) == .withdraw)
    #expect(gone.observe(apps: [], idle: true, now: at(340)) == .none)
    #expect(gone == { var fresh = MeetingDetector(); _ = fresh.observe(apps: [], idle: true, now: at(40)); return fresh }())

    #expect(MeetingDetector.displayName("zoom.us") == "Zoom" && MeetingDetector.displayName("Google Chrome") == "Google Chrome")
}
