import Foundation
import Synchronization
import Testing
@testable import quill

@Test func idleIsMeasuredInAudioAndConfirmedWordsCountAsSpeech() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let session = StreamingSession(dir: dir, meet: false, previousVoices: 0) { true }
    #expect(session.idleSeconds == nil)
    _ = session.attach(track: "mic.caf") { 0 }
    _ = session.attach(track: "system.caf") { 0 }
    #expect(session.idleSeconds == 0)

    let quiet = Data(count: 48_000 * 2)                                  // one second of digital silence
    let loud = Data(repeating: 0x40, count: 48_000 * 2)                   // every sample 0x4040
    #expect(StreamingSession.rms(quiet) == 0 && StreamingSession.rms(loud) > StreamingSession.speechRMS)
    func hear(_ seconds: Int, _ buffer: Data, on tracks: [String] = ["mic.caf", "system.caf"]) {
        for _ in 0..<seconds { for track in tracks { session.heard(buffer, track: track, sampleRate: 48_000) } }
    }
    // Ten quiet seconds, the lid closed for ten minutes (no audio at all),
    // ten more quiet seconds: twenty seconds idle, not ten minutes.
    hear(10, quiet)
    hear(10, quiet)
    #expect(session.idleSeconds == 20)
    // Speech on either track ends the silence; the quieter track sets the pace.
    hear(1, loud, on: ["system.caf"])
    hear(30, quiet)
    #expect(session.idleSeconds == 30)
    hear(200, quiet, on: ["mic.caf"])
    #expect(session.idleSeconds == 30)

    // Four minutes below the level threshold, but the provider keeps
    // confirming words from a far microphone: not idle.
    hear(240, quiet)
    #expect(session.idleSeconds == 270)
    session.locked([TimedWord(text: "Quiet", start: 0.2, end: 0.5), TimedWord(text: "voice.", start: 0.6, end: 1.0)],
                   base: 238, track: "mic.caf")
    #expect(session.idleSeconds == 0)
    hear(30, quiet)
    // An event with no words is not speech, and a buffer before the format is known adds nothing.
    session.locked([], base: 268, track: "system.caf")
    session.heard(quiet, track: "mic.caf", sampleRate: 0)
    #expect(session.idleSeconds == 30)

    let live = session.liveSegments()
    #expect(live.map(\.text) == ["Quiet voice."] && live.first?.speaker == "me" && live.first?.start == 238.2)
    session.cancel()
    let saved = try #require(StreamingIndex.read(from: dir)?["mic.caf"])
    #expect(saved.words.map(\.text) == ["Quiet", "voice."] && saved.words.first?.start == 238.2)
}

private func provider(_ json: String) throws -> [XAIWord] {
    try JSONDecoder().decode([XAIWord].self, from: Data(json.utf8))
}

@Test func everyWordTheProviderLocksIsKeptExactlyOnce() throws {
    // The next word starts before the previous one ended: "not" must survive.
    var locked = LockedWords(diarize: false)
    let first = locked.take(try provider(#"[{"text":"we","start":0.0,"end":0.4},{"text":"agreed","start":0.4,"end":1.0}]"#))
    let second = locked.take(try provider(#"[{"text":"not","start":0.88,"end":1.2},{"text":"to","start":1.2,"end":1.3},{"text":"ship","start":1.3,"end":1.7}]"#))
    #expect((first + second).map(\.text) == ["we", "agreed", "not", "to", "ship"] && locked.consumedEnd == 1.7)

    // Finals restate what came before, exactly or with times nudged: no duplicates.
    locked = LockedWords(diarize: false)
    _ = locked.take(try provider(#"[{"text":"a","start":0.0,"end":0.5}]"#))
    #expect(locked.take(try provider(#"[{"text":"a","start":0.0,"end":0.5},{"text":"b","start":0.5,"end":0.9}]"#)).map(\.text) == ["b"])
    #expect(locked.take(try provider(#"[{"text":"a","start":0.02,"end":0.48},{"text":"b","start":0.5,"end":0.93},{"text":"c","start":0.9,"end":1.2}]"#)).map(\.text) == ["c"])
    // The same word said twice in a row is two words.
    #expect(locked.take(try provider(#"[{"text":"no","start":1.3,"end":1.5},{"text":"no","start":1.6,"end":1.8}]"#)).map(\.text) == ["no", "no"])

    // Quick repeats inside one final and across two are all kept: "I I
    // think", a code read out digit by digit, a second "bye".
    locked = LockedWords(diarize: false)
    let stutter = locked.take(try provider(#"[{"text":"I","start":0.0,"end":0.1},{"text":"I","start":0.15,"end":0.25},{"text":"think","start":0.3,"end":0.6}]"#))
    let digits = locked.take(try provider(#"[{"text":"0","start":1.0,"end":1.1},{"text":"0","start":1.11,"end":1.21},{"text":"7","start":1.22,"end":1.4}]"#))
    let turns = locked.take(try provider(#"[{"text":"no","start":2.0,"end":2.1},{"text":"yeah","start":2.1,"end":2.2},{"text":"no","start":2.2,"end":2.3}]"#))
    let bye = locked.take(try provider(#"[{"text":"bye","start":3.0,"end":3.2}]"#)) + locked.take(try provider(#"[{"text":"bye","start":3.25,"end":3.4}]"#))
    #expect((stutter + digits + turns + bye).map(\.text) == ["I", "I", "think", "0", "0", "7", "no", "yeah", "no", "bye", "bye"])
    // And the whole lot restated afterwards still adds nothing.
    #expect(locked.take(try provider(#"[{"text":"0","start":1.0,"end":1.1},{"text":"0","start":1.11,"end":1.21},{"text":"7","start":1.22,"end":1.4},{"text":"bye","start":3.0,"end":3.2},{"text":"bye","start":3.26,"end":3.41}]"#)).isEmpty)

    // Zero-length words are words.
    locked = LockedWords(diarize: false)
    let zero = locked.take(try provider(#"[{"text":"uh","start":0.0,"end":0.0},{"text":"ok","start":0.0,"end":0.3}]"#))
        + locked.take(try provider(#"[{"text":"hm","start":0.3,"end":0.3},{"text":"yes","start":0.3,"end":0.6}]"#))
    #expect(zero.map(\.text) == ["uh", "ok", "hm", "yes"])

    // Out of order within an event, and a late arrival shortly behind.
    locked = LockedWords(diarize: false)
    let unordered = locked.take(try provider(#"[{"text":"late","start":5.0,"end":5.5},{"text":"early","start":1.0,"end":1.4}]"#))
        + locked.take(try provider(#"[{"text":"mid","start":3.0,"end":3.4}]"#))
    #expect(unordered.map(\.text) == ["late", "early", "mid"])

    // One impossible end time neither stalls the stream nor reaches the transcript.
    locked = LockedWords(diarize: false)
    let glitch = locked.take(try provider(#"[{"text":"glitch","start":1.0,"end":99999.0}]"#), limit: 2.0)
    let after = locked.take(try provider(#"[{"text":"everything","start":2.0,"end":2.5},{"text":"else","start":2.5,"end":3.0}]"#), limit: 3.2)
    #expect(glitch.map(\.end) == [2.0] && after.map(\.text) == ["everything", "else"] && locked.consumedEnd == 3.0)
    #expect(locked.take(try provider(#"[{"text":"bad","start":-1,"end":0.5}]"#)).isEmpty)

    // A whole-connection restatement long after the fact adds nothing, even
    // with revised times.
    locked = LockedWords(diarize: false)
    let history = (0..<600).map { #"{"text":"w\#($0)","start":\#(Double($0)),"end":\#(Double($0) + 0.5)}"# }.joined(separator: ",")
    #expect(locked.take(try provider("[\(history)]")).count == 600)
    let revised = (0..<600).map { #"{"text":"w\#($0)","start":\#(Double($0) + 0.4),"end":\#(Double($0) + 0.9)}"# }.joined(separator: ",")
    #expect(locked.take(try provider("[\(history)]")).isEmpty)
    #expect(locked.take(try provider("[\(revised)]")).allSatisfy { $0.start > 594 })
}

@Test func sentencesBreakAtSentenceEndsNotAtEveryDot() {
    func segments(_ words: [(String, Double)]) -> [String] {
        var clock = 0.0
        let timed = words.map { text, pause -> TimedWord in
            clock += pause
            defer { clock += 0.3 }
            return TimedWord(text: text, start: clock, end: clock + 0.3)
        }
        return Segmentizer.segments(from: timed).map(\.text)
    }
    let run = ["Dr.", "Smith", "paid", "$3.", "5", "million", "to", "the", "U.S.", "office."].map { ($0, 0.05) }
    #expect(segments(run) == ["Dr. Smith paid $3. 5 million to the U.S. office."])
    #expect(segments([("Done.", 0), ("Next", 0.05), ("item?", 0.05), ("Yes!", 0.05), ("ok", 0.05)]) == ["Done.", "Next item?", "Yes!", "ok"])
    // Closing quotes and brackets are looked through.
    #expect(segments([("He", 0), ("said", 0.05), ("\"stop.\"", 0.05), ("Then", 0.05), ("(really?)", 0.05), ("we", 0.05), ("left.”", 0.05), ("Fin", 0.05)])
        == ["He said \"stop.\"", "Then (really?)", "we left.”", "Fin"])
    // A real pause after a full stop is a break even before a lower-case word,
    // and a list number starts its own sentence.
    #expect(segments([("it", 0), ("works.", 0.05), ("and", 0.4), ("then", 0.05)]) == ["it works.", "and then"])
    #expect(segments([("Step", 0), ("one.", 0.05), ("2", 0.05), ("is", 0.05), ("next.", 0.05)]) == ["Step one.", "2 is next."])
    #expect(segments([("the", 0), ("U.S.", 0.05), ("Then", 0.05), ("we", 0.05)]) == ["the U.S.", "Then we"])
    #expect(segments([]).isEmpty)
}

@Test func liveTranscriptLogSurvivesATornTailAndAResume() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("transcript.streaming.jsonl")
    let whole = #"{"track":"mic.caf","base":1.5,"words":[{"text":"hi","start":0,"end":0.2}]}"# + "\n"
        + #"{"track":"mic.caf","gap":[3,5]}"# + "\n"
    let torn = #"{"track":"mic.caf","base":9,"wor"#
    // The app died mid-append: everything before the torn tail still counts.
    try Data((whole + torn).utf8).write(to: log)
    #expect(StreamingSession.endsMidLine(log))
    let kept = try #require(StreamingIndex.read(from: dir)?["mic.caf"])
    #expect(kept.words.map(\.text) == ["hi"] && kept.gaps.count == 1 && !kept.finished)
    // Damage anywhere else still means the log cannot be trusted.
    try Data((torn + "\n" + whole).utf8).write(to: log)
    #expect(StreamingIndex.read(from: dir) == nil && !StreamingSession.endsMidLine(log))
    try Data((whole + torn + "\n").utf8).write(to: log)
    #expect(StreamingIndex.read(from: dir) == nil)

    // A resumed leg starts on a fresh line, one whole record per write.
    try Data((whole + torn).utf8).write(to: log)
    let session = StreamingSession(dir: dir, meet: false, previousVoices: 0) { true }
    session.locked([TimedWord(text: "again", start: 0, end: 0.4)], base: 2, track: "mic.r1.caf")
    session.cancel()
    let text = try String(contentsOf: log, encoding: .utf8)
    #expect(text.hasPrefix(whole + torn + "\n{") && text.hasSuffix("}\n") && !StreamingSession.endsMidLine(log))
    #expect(text.split(separator: "\n").count == 4)
}

@Test func streamAccountsForItsTailAndBacksOffFromAFlappingServer() async {
    // What no locked word covers on a live connection is the tail to repair.
    #expect(StreamingSttClient.tail(base: 100, locked: 20, position: 3_600) == 120.0..<3_600.0)
    #expect(StreamingSttClient.tail(base: 100, locked: 0, position: 130) == 100.0..<130.0)
    #expect(StreamingSttClient.tail(base: 100, locked: 30, position: 130) == nil)
    // A connection has to stay up before the retry delay starts over.
    let opened = DispatchTime.now()
    #expect(!StreamingSttClient.stable(since: opened, now: opened + .seconds(29)))
    #expect(StreamingSttClient.stable(since: opened, now: opened + .seconds(30)))
    #expect(!StreamingSttClient.stable(since: opened + .seconds(5), now: opened))

    // A track that never connected has no account of itself: it must not be
    // marked finished, or its audio would be taken for silence.
    let client = StreamingSttClient(sampleRate: 48_000)
    let finished = Mutex(0)
    client.onFinished = { finished.withLock { $0 += 1 } }
    client.onGap = { _, _ in finished.withLock { $0 += 100 } }
    client.send(Data(count: 96_000))
    await client.finish()
    await client.finish()
    #expect(finished.withLock { $0 } == 0)
}
