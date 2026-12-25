import Foundation
import Testing
@testable import quill

private func turn(_ speaker: String, _ start: Int, _ end: Int, _ text: String, voice: Int? = nil) -> Transcript.Segment {
    .init(speaker: speaker, start_ms: start, end_ms: end, text: text, voice: voice)
}

@Test func microphoneEchoOfTheOtherSideIsMarkedAndNothingIsRemoved() throws {
    let remote = "We measured the courtyard yesterday and eighty chairs fit along the brick wall."
    let transcript = [
        turn("them", 10_000, 15_000, remote),
        // The laptop speakers played it into the microphone: same words, slightly
        // later, one misheard, different punctuation and case.
        turn("me", 10_400, 15_600, "we measured the courtyard yesterday and eighty shares fit along the brick wall"),
        turn("me", 16_500, 19_000, "Great, let's hold the first two rows for accessible seating."),
        turn("Speaker 2", 20_000, 24_000, "I can check the sight lines on Thursday before the sound check.", voice: 2),
        turn("me", 20_300, 24_500, "I can check the sight lines on Thursday before the sound check"),
        // Agreement in the same words is too short to call an echo.
        turn("them", 30_000, 31_000, "Yes, sounds good."),
        turn("me", 30_200, 31_100, "Yes, sounds good."),
        // The same sentence said a minute later is the user's own.
        turn("me", 90_000, 95_000, remote),
        // Repeating it back once the other side has finished is not an echo.
        turn("them", 40_000, 43_000, "So the deadline is Friday the fifth at noon."),
        turn("me", 43_400, 46_400, "The deadline is Friday the fifth at noon, got it."),
        // Mostly the user's own words with a little bleed stays.
        turn("them", 100_000, 104_000, "Doors open forty five minutes before the film starts tonight."),
        turn("me", 100_500, 106_000, "Hang on, before the film starts can we confirm who brings the projector and the cables?"),
    ]
    let cleaned = TranscriptCleanup.apply(transcript)
    // Nothing is removed or reworded: the two echoes are only marked.
    #expect(cleaned.echoes == 2 && cleaned.segments.count == transcript.count)
    #expect(cleaned.segments.map(\.text) == transcript.sorted { $0.start_ms < $1.start_ms }.map(\.text))
    #expect(cleaned.segments.filter { $0.echo == true }.map(\.start_ms) == [10_400, 20_300])
    #expect(cleaned.segments.filter { $0.echo == true }.allSatisfy { $0.speaker == "me" })

    // With nobody on the other track nothing can be an echo, and the result
    // is the input.
    let alone = [turn("me", 0, 4_000, remote), turn("me", 5_000, 9_000, remote)]
    #expect(TranscriptCleanup.apply(alone).segments == alone)
    #expect(TranscriptCleanup.apply([]).segments.isEmpty)
    // Running it again changes nothing.
    #expect(TranscriptCleanup.apply(cleaned.segments).segments == cleaned.segments)

    // The mark is one optional key: older readers ignore it, and a segment
    // without a finding is written exactly as before.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let plain = String(decoding: try encoder.encode(cleaned.segments[0]), as: UTF8.self)
    let marked = String(decoding: try encoder.encode(cleaned.segments[1]), as: UTF8.self)
    #expect(!plain.contains("echo") && marked.contains(#""echo":true"#))
    let old = #"{"speaker":"me","start_ms":0,"end_ms":10,"text":"x"}"#
    #expect(try JSONDecoder().decode(Transcript.Segment.self, from: Data(old.utf8)).echo == nil)
}

@Test func segmentsComeOutInStartOrderOnTheClock() {
    let messy = [
        turn("them", 5_000, 4_000, "ends before it starts"),
        turn("me", -200, 900, "starts before zero"),
        turn("me", 5_000, 6_000, "same start, later in the input"),
        turn("them", 1_000, 2_000, "second"),
    ]
    let ordered = TranscriptCleanup.ordered(messy)
    #expect(ordered.map(\.text) == ["starts before zero", "second", "ends before it starts", "same start, later in the input"])
    #expect(ordered.map(\.start_ms) == [0, 1_000, 5_000, 5_000])
    #expect(ordered.allSatisfy { $0.end_ms >= $0.start_ms })
    #expect(TranscriptCleanup.commonInOrder(["a", "b", "c", "d"], ["x", "a", "c", "y", "d"]) == 3)
    #expect(TranscriptCleanup.words("Let's go — 3 o'clock, OK?") == ["let", "s", "go", "3", "o", "clock", "ok"])
}
