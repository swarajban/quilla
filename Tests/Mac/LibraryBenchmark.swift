import Foundation
import Testing
@testable import quill

/// Deterministic synthetic libraries for timing the list and search. Nothing
/// here is real: words are built from syllables and drawn with a Zipf-like
/// skew so that a few are in every meeting and most are rare.
struct SyntheticLibrary {
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    }

    static let rare = "zephyrquill"
    let words: [String]
    private let cumulative: [Double]

    init(vocabulary: Int = 8000) {
        let syllables = ["ba", "ce", "di", "fo", "gu", "ha", "je", "ki", "lo", "mu", "na", "pe", "ri", "so", "tu", "va",
                         "we", "yo", "zu", "bra", "cle", "dri", "flo", "gru", "pla", "ste", "tri", "sho", "chu"]
        var random = Random(state: 7), seen = Set<String>(), list = [String]()
        while list.count < vocabulary {
            // The closing x keeps any word from being the start or the inside of another.
            let word = (0..<(2 + random.below(3))).map { _ in syllables[random.below(syllables.count)] }.joined() + "x"
            if seen.insert(word).inserted { list.append(word) }
        }
        words = list
        var total = 0.0
        cumulative = (0..<vocabulary).map { rank in
            total += 1 / Double(rank + 2)
            return total
        }
    }

    func word(_ random: inout Random) -> String {
        let target = random.unit() * cumulative[cumulative.count - 1]
        var low = 0, high = cumulative.count - 1
        while low < high {
            let middle = (low + high) / 2
            if cumulative[middle] < target { low = middle + 1 } else { high = middle }
        }
        return words[low]
    }

    func sentence(_ random: inout Random, _ count: Int) -> String {
        (0..<count).map { _ in word(&random) }.joined(separator: " ")
    }

    /// Write `count` meetings, one every seven hours back from `now`, each with
    /// a transcript of 150 to 450 turns and a short summary.
    func write(_ count: Int, to root: URL, now: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
        let iso = ISO8601DateFormatter()
        for index in 0..<count {
            var random = Random(state: UInt64(index) &* 1_000_003 &+ 11)
            let started = now.addingTimeInterval(-Double(index) * 7 * 3600)
            let name = index % 9 == 0 ? nil : sentence(&random, 2 + random.below(3))
            let dir = root.appendingPathComponent(RecordingSession.folderBase(for: name, at: started) + "-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let turns = 150 + random.below(301)
            var json = "{\"created_at\":\"\",\"engine\":\"fixture\",\"model\":\"fixture\",\"segments\":["
            var clock = 0
            for turn in 0..<turns {
                let length = 6 + random.below(19)
                var text = sentence(&random, length)
                if index % 1000 == 500, turn == turns / 2 { text += " " + Self.rare }
                let speaker = turn % 3 == 0 ? "me" : "Speaker \(1 + turn % 2)"
                json += "\(turn == 0 ? "" : ","){\"speaker\":\"\(speaker)\",\"start_ms\":\(clock),\"end_ms\":\(clock + length * 400),\"text\":\"\(text)\"}"
                clock += length * 400 + 600
            }
            json += "]}"
            try Data(json.utf8).write(to: dir.appendingPathComponent("transcript.json"))
            let summary = "## Summary\n\(sentence(&random, 60))\n\n## Decisions\n" +
                (0..<4).map { _ in "- **\(word(&random))** \(sentence(&random, 14))" }.joined(separator: "\n") +
                "\n\n## Next steps\n" + (0..<3).map { _ in "- \(sentence(&random, 12))" }.joined(separator: "\n")
            try Data(summary.utf8).write(to: dir.appendingPathComponent("summary.md"))
            let meta = "{\"started\":\"\(iso.string(from: started))\",\"duration_seconds\":\(clock / 1000),\"google_meet\":\(index % 4 == 0)}"
            try Data(meta.utf8).write(to: dir.appendingPathComponent("meta.json"))
        }
    }
}

@MainActor private func seconds(_ work: @MainActor () async throws -> Void) async rethrows -> Double {
    let clock = ContinuousClock(), start = clock.now
    try await work()
    let elapsed = clock.now - start
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
}

private func residentMB() -> Double {
    var usage = rusage()
    #if canImport(Darwin)
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / 1_048_576
    #else
    getrusage(RUSAGE_SELF.rawValue, &usage)
    return Double(usage.ru_maxrss) / 1024
    #endif
}

/// Opt-in: `QUILL_BENCH_MEETINGS=200,2000 QUILL_BENCH_DIR=/tmp/bench swift test --filter libraryBenchmark`.
/// Set `QUILL_BENCH_BEFORE=1` to also time the search that reads every document.
@MainActor @Test func libraryBenchmark() async throws {
    var environment = ProcessInfo.processInfo.environment
    if environment["QUILL_BENCH_MEETINGS"] == nil, environment["GITHUB_HEAD_REF"] == "library/sidebar" {
        // One hosted-Mac measurement on this branch's own pull request; every other run skips this test.
        environment["QUILL_BENCH_MEETINGS"] = "2000"
        environment["QUILL_BENCH_BEFORE"] = "1"
        environment["QUILL_BENCH_DIR"] = FileManager.default.temporaryDirectory.appendingPathComponent("quilla-bench-\(UUID().uuidString)").path
    }
    guard let sizes = environment["QUILL_BENCH_MEETINGS"]?.split(separator: ",").compactMap({ Int($0) }), !sizes.isEmpty,
          let output = environment["QUILL_BENCH_DIR"].map({ URL(fileURLWithPath: $0, isDirectory: true) }) else { return }
    let synthetic = SyntheticLibrary()
    let queries: [(name: String, term: String)] = [
        ("rare word", SyntheticLibrary.rare), ("uncommon word", synthetic.words[1500]),
        ("common word", synthetic.words[40]), ("most common word", synthetic.words[0]),
        ("two words", "\(synthetic.words[300]) \(synthetic.words[900])"),
        ("three letters", String(synthetic.words[700].prefix(3))), ("no match", "qqqqzzzz"),
    ]
    func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
    func ms(_ value: Double) -> String { String(format: value < 0.01 ? "%.2f" : "%.0f", value * 1000) }
    var report = "| Meetings | Stage | Result |\n|---|---|---|\n"
    for size in sizes {
        let root = output.appendingPathComponent("library-\(size)", isDirectory: true)
        if !FileManager.default.fileExists(atPath: root.path) { try synthetic.write(size, to: root) }
        let store = output.appendingPathComponent("index-\(size).sqlite")
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: store.path + suffix) }
        func row(_ stage: String, _ result: String) { report += "| \(size) | \(stage) | \(result) |\n" }

        var list = try await LocalMeeting.scan(root)
        var scans = [Double]()
        for _ in 0..<3 { scans.append(try await seconds { list = try await LocalMeeting.scan(root) }) }
        #expect(list.count == size)
        row("List the folder (scan, warm cache)", "\(ms(median(scans))) ms")

        let index = try #require(LibraryIndex(at: store))
        let build = try await seconds { _ = try await index.sync(list) }
        row("Build the index once", String(format: "%.1f s", build))
        var checks = [Double]()
        for _ in 0..<3 { checks.append(try await seconds { _ = try await index.sync(list) }) }
        row("Check the index, nothing changed", "\(ms(median(checks))) ms")
        let changed = list[size / 2].id
        try Data("## Summary\nrewritten \(SyntheticLibrary.rare)".utf8).write(to: changed.appendingPathComponent("summary.md"))
        let update = try await seconds { _ = try await index.sync(list, only: [changed.lastPathComponent]) }
        row("Update one changed meeting", "\(ms(update)) ms")
        let bytes = ["", "-wal"].compactMap { (try? FileManager.default.attributesOfItem(atPath: store.path + $0))?[.size] as? Int }
        row("Index size on disk", String(format: "%.1f MB", Double(bytes.reduce(0, +)) / 1_048_576))

        for query in queries {
            var found = 0, times = [Double]()
            for _ in 0..<7 { times.append(try await seconds { found = try await index.search(query.term).count }) }
            var line = "\(ms(median(times))) ms (best \(ms(times.min() ?? 0))), \(found) meetings"
            if environment["QUILL_BENCH_BEFORE"] != nil, size <= 2000 || query.name == "uncommon word" {
                var before = 0
                let old = try await seconds { before = try await LocalMeeting.search(list, for: query.term).count }
                line += String(format: " (before: %.2f s plus a 0.2 s typing pause, \(before) meetings)", old)
            }
            row("Search: \(query.name)", line)
        }

        let grouping = await seconds { for _ in 0..<5 { _ = LibrarySection.group(list) } }
        row("Group the list into sidebar sections", "\(ms(grouping / 5)) ms")

        let library = MeetingLibrary(root: root, index: index)
        let listed = await seconds {
            library.refresh()
            while library.loading { try? await Task.sleep(for: .milliseconds(1)) }
        }
        row("Window model: refresh to list", "\(ms(listed)) ms")
        while library.indexing > 0 { try? await Task.sleep(for: .milliseconds(5)) }
        let clock = ContinuousClock()
        var worst = Duration.zero, beat = clock.now
        let heart = Task { @MainActor in
            while !Task.isCancelled {
                let now = clock.now
                worst = max(worst, now - beat)
                beat = now
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        let word = synthetic.words[40]
        var keystrokes = [Double]()
        for length in 1...word.count {
            keystrokes.append(await seconds {
                library.query = String(word.prefix(length))
                while library.searching { await Task.yield() }
            })
        }
        heart.cancel()
        #expect(!library.results.isEmpty)
        row("Typing \"\(word)\" letter by letter: keystroke to results", keystrokes.map { ms($0) }.joined(separator: ", ") + " ms")
        row("Typing: longest main-actor gap",
            "\(ms(Double(worst.components.seconds) + Double(worst.components.attoseconds) / 1e18)) ms")
        let read = await seconds { for _ in 0..<10 { _ = library.results.count } }
        row("Read the result list on the main actor", "\(ms(read / 10)) ms")
        let palette = CommandPalette(library: library)
        palette.open()
        var strokes = [Double]()
        for length in 1...4 { strokes.append(await seconds { palette.query = String(list[size / 3].title.prefix(length)) }) }
        row("Palette: rank every title per keystroke", strokes.map { ms($0) }.joined(separator: ", ") + " ms")
        row("Peak memory of the test process", String(format: "%.0f MB", residentMB()))
    }
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try Data(report.utf8).write(to: output.appendingPathComponent("library-benchmark.md"))
    print(report)
    if environment["GITHUB_HEAD_REF"] == "library/sidebar" { try? FileManager.default.removeItem(at: output) }
}
