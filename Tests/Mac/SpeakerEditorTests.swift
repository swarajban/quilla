import AppKit
import SwiftUI
import Testing
@testable import quill

@MainActor @Test func speakerEditorOffersParticipantsAndPutsNamesBack() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning", meet: true)
    #expect(MeetSpeakerEditor.participants(in: dir).isEmpty)
    let context: [String: Any] = ["title": "Courtyard planning", "participants": [
        "Ari Lund", " Lee  Okafor ", "ari lund", "Speaker 2", "me", "jo@example.com", "", "Jo Marsh",
    ]]
    try JSONSerialization.data(withJSONObject: context).write(to: dir.appendingPathComponent("context.json"))
    #expect(MeetSpeakerEditor.participants(in: dir) == ["Ari Lund", "Lee Okafor", "Jo Marsh"])
    try Data("[1, 2]".utf8).write(to: dir.appendingPathComponent("context.json"))
    #expect(MeetSpeakerEditor.participants(in: dir).isEmpty)

    var named = turns
    named[1].speaker = "Ari Lund"
    named[4].speaker = "Ari Lund"
    let transcript = Transcript(engine: "fixture", model: "fixture", created_at: "", segments: named, meetTrackCount: 2)
    #expect(MeetSpeakerEditor.measure([1, 4], in: transcript) == "2 turns · 16 sec")
    #expect(MeetSpeakerEditor.measure([2], in: transcript) == "1 turn · 7 sec")
    let review = MeetSpeakerEditor.Review(transcript)
    #expect(!review.changed && review.edits.names == [1: "Ari Lund", 2: ""])
    review.edits.names[2] = "Lee Okafor"
    review.edits.exceptions[4] = "Jo Marsh"
    #expect(review.changed)
    #expect(try review.edits.edited().segments.map(\.speaker) == ["me", "Ari Lund", "Lee Okafor", "me", "Jo Marsh"])
    review.revert()
    #expect(!review.changed)
    #expect(try review.edits.edited() == transcript)

    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    _ = NSApplication.shared
    try fixture.tone("mic.caf", in: dir, seconds: 56)
    try fixture.tone("system.caf", in: dir, seconds: 56, hertz: 330)
    try fixture.tracks(in: dir, mic: ["mic.caf"], system: ["system.caf"], micOffsets: [0], systemOffsets: [0])
    let player = MeetingPlayer.forRecordings()
    await player.load(dir)
    #expect(player.available)
    review.edits.names[2] = "Lee Okafor"
    let editor = MeetSpeakerEditor(review: review, title: "Courtyard planning", participants: ["Ari Lund", "Lee Okafor", "Jo Marsh"],
                                   player: player)
    let window = editor.makePanel()
    window.isReleasedWhenClosed = false
    let view = try #require(window.contentView)
    window.orderFront(nil)
    defer { window.close() }
    for dark in [false, true] {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(400))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        #expect(view.bounds.size == NSSize(width: 620, height: 560))
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        let pixels = view.convertToBacking(view.bounds).size
        #expect(bitmap.pixelsWide == Int(pixels.width) && bitmap.pixelsHigh == Int(pixels.height))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("speakers-\(dark ? "dark" : "light").png"))
    }
}
@MainActor @Test func speakerSamplesRespectCaptureWithoutAMountedEditor() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning")
    try fixture.tone("mic.caf", in: dir, seconds: 3)
    try fixture.tracks(in: dir, mic: ["mic.caf"], system: [], micOffsets: [0], systemOffsets: [])
    let library = MeetingLibrary(root: fixture.root)
    let sample = library.beginSpeakerReview()
    await sample.load(dir)
    #expect(sample.available && !sample.held)
    sample.play()
    library.startingDir = dir
    #expect(sample.held && !sample.playing)
    sample.play(from: 1)
    #expect(!sample.playing)
    let next = library.beginSpeakerReview()
    #expect(next.held)
    library.started(LocalMeeting(id: dir, started: fixture.now, duration: 0, meet: false), stream: nil)
    library.startingDir = nil
    #expect(next.held)
    library.stopped(processing: false)
    #expect(!next.held && !next.playing && sample.held)
}
