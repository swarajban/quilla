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

@Test func removedTurnDoesNotStealLaterTimecode() throws {
    let text = try finalize(["Old", "Plan", "Meet here"], as: "Plan. Meet here.")
    #expect(text == "[00:01:05] Plan.\n[00:01:10] Meet here.")
}

@Test func repeatedFinalWordsAreConsumedOnlyOnce() throws {
    let text = try finalize(["Yes", "Maybe", "Yes", "Yes"], as: "Yes. No. Yes!")
    #expect(text == "[00:01:00] Yes.\n[00:01:05] No.\n[00:01:15] Yes!")
}

@Test func finalTimingKeepsUnmatchedUnicodeAndSpacing() throws {
    let text = try finalize(["Start", "山", "Fin"], as: "Start: 改訂済み   文。 Fin.")
    #expect(text == "[00:01:00] Start:\n[00:01:05] 改訂済み   文。\n[00:01:10] Fin.")
}
