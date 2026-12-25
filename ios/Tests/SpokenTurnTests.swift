import Foundation
import Testing
@testable import QuillaCore

@Test func transcriptPresentationDoesNotChangeTheDraftOrUpload() throws {
    let meeting = Meeting(title: "Plan", transcript: "[00:11:23] First part then more", interim: "then more")
    let draft = try JSONEncoder().encode(meeting)
    let turn = SpokenTurn(meeting.annotatedTranscript[...])
    #expect(turn.time == "11:23" && turn.confirmed == "First part ")
    #expect(turn.provisional == "then more")
    #expect(try JSONDecoder().decode(Meeting.self, from: draft).transcript == "[00:11:23] First part then more")
    let upload = try JSONEncoder().encode(Meeting.Upload(meeting: meeting))
    let fields = try JSONSerialization.jsonObject(with: upload) as? NSDictionary
    #expect(fields?["transcript"] as? String == "[00:11:23] First part [Unconfirmed] then more")
}

@Test func transcriptPresentationSupportsLongAndShortClocks() {
    for label in ["1:23", "10:12", "01:02:03", "126:15:39"] {
        let turn = SpokenTurn("[\(label)] [Unconfirmed] On the trail"[...])
        #expect(turn.time == label && turn.confirmed.isEmpty && turn.provisional == "On the trail")
    }
}

@Test func transcriptPresentationPreservesContentThatLooksLikeMetadata() {
    for line in ["[speaker] Hello", "[09:99] Later", "[00:21]No space", "[Unconfirmed]", "文字 [12:34] text", "text[Unconfirmed] test"] {
        let turn = SpokenTurn(line[...])
        #expect(turn.time == nil && turn.provisional == nil && turn.confirmed == line[...])
    }
}
