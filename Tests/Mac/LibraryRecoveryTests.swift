import Foundation
import Testing
@testable import quill

@MainActor @Test func addingPartialLiveWordsKeepsFullTranscriptionAvailable() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = fixture.root.appendingPathComponent("2026-11-02-0915", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let audio = dir.appendingPathComponent("mic.caf")
    let words = dir.appendingPathComponent("transcript.streaming.jsonl")
    let lines = """
        {"track":"mic.caf","base":0,"words":[{"text":"Start","start":0,"end":1}]}
        {"track":"mic.caf","gap":[1,3600]}
        """
    try Data("synthetic".utf8).write(to: audio)
    try Data(lines.utf8).write(to: words)
    let library = MeetingLibrary(root: fixture.root, index: nil)
    #expect(library.findUnlisted(fixture.root).isEmpty)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: audio.path)
    library.refresh()
    for _ in 0..<400 where library.unlisted.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    let candidate = try #require(library.unlisted.first)
    #expect(candidate.liveWords == 1)
    library.recover(candidate)
    for _ in 0..<400 where library.selection != dir { try await Task.sleep(for: .milliseconds(10)) }
    #expect(library.recoveryNotice?.contains("60:00") == true)
    #expect(library.recoveryNotice?.contains("couldn’t read mic.caf") == true)
    #expect(library.recoveryNotice?.contains("full recording") == false)
    #expect(try Data(contentsOf: words) == Data(lines.utf8))
    #expect(try Data(contentsOf: audio) == Data("synthetic".utf8))
    #expect(MeetingSidecar.missing("transcript.json", in: dir))
    #expect(WorkLedger.entries(in: fixture.root).isEmpty)
    guard case .untranscribed(.consent(let ask)) = MeetingWork.state(of: dir, policy: .xai) else {
        Issue.record("Expected a request for confirmation before transcription")
        return
    }
    try MeetingPolicy.grant(ask)
    #expect(MeetingWork.state(of: dir, policy: .xai) == .untranscribed(nil))
    #expect(WorkLedger.entries(in: fixture.root).isEmpty)
}
