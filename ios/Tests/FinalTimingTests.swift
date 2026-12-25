import Foundation
import Testing
@testable import QuillaCore

private func finalize(_ turns: [String], as full: String) throws -> String {
    var transcript = Transcript(offset: 60_000)
    for (index, text) in turns.enumerated() {
        try transcript.apply(Event(type: "transcript.partial", id: nil, text: text, start: Double(index * 5),
                                   duration: nil, is_final: true, speech_final: true))
    }
    try transcript.apply(Event(type: "transcript.done", id: nil, text: full, start: nil, duration: nil,
                               is_final: nil, speech_final: nil))
    return transcript.text
}

@Test func providerCorrectionDoesNotEraseLaterTimecodes() throws {
    let text = try finalize(["Opening", "Bring a map", "Meet at nine.", "Ready?"],
                            as: "Opening. Bring two trail maps. Meet at nine! Ready.")
    #expect(text == """
        [00:01:00] Opening.
        [00:01:05] Bring two trail maps.
        [00:01:10] Meet at nine!
        [00:01:15] Ready.
        """)
}

@Test func missingFirstTurnIsNotRemovedBySuffixOnlyFinal() throws {
    let text = try finalize(["Old", "Plan", "Meet here"], as: "Plan. Meet here.")
    #expect(text == "[00:01:00] Old\n[00:01:05] Plan\n[00:01:10] Meet here")
}

@Test func repeatedFinalWordsAreConsumedOnlyOnce() throws {
    let text = try finalize(["Yes", "Maybe", "Yes", "Yes"], as: "Yes. No. Yes!")
    #expect(text == "[00:01:00] Yes\n[00:01:05] Maybe\n[00:01:10] Yes\n[00:01:15] Yes")
}

@Test(arguments: ["First decision.", "Second decision.", "First decision. Second", "Second"])
func truncatedFinalCannotDeleteConfirmedSpeech(_ full: String) throws {
    let text = try finalize(["First decision.", "Second decision."], as: full)
    #expect(text == "[00:01:00] First decision.\n[00:01:05] Second decision.")
}

@Test func caseAndWordChangesRetainEveryTimestamp() throws {
    let text = try finalize(["okay so.", "next step.", "done."], as: "Okay so. Next stop. Done.")
    #expect(text == "[00:01:00] Okay so.\n[00:01:05] Next stop.\n[00:01:10] Done.")
}

@Test func truncatedFinalPreservesLockedAndProvisionalFlags() throws {
    var transcript = Transcript(offset: 0)
    for (index, text) in ["First", "Second", "Maybe"].enumerated() {
        try transcript.apply(Event(type: "transcript.partial", id: nil, text: text, start: Double(index),
                                   duration: nil, is_final: index != 2, speech_final: false))
    }
    try transcript.apply(Event(type: "transcript.done", id: nil, text: "First", start: nil, duration: nil,
                               is_final: nil, speech_final: nil))
    #expect(transcript.confirmedText == "[00:00:00] First Second")
    #expect(transcript.interimText == "Maybe" && transcript.done)
}

@Test func finalTimingKeepsUnmatchedUnicodeAndSpacing() throws {
    let text = try finalize(["Start", "山", "Fin"], as: "Start: 改訂済み   文。 Fin.")
    #expect(text == "[00:01:00] Start:\n[00:01:05] 改訂済み   文。\n[00:01:10] Fin.")
}
