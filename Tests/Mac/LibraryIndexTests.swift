import Foundation
import Testing
@testable import quill

private func open(_ fixture: Fixtures) throws -> LibraryIndex {
    try #require(LibraryIndex(at: fixture.root.appendingPathComponent(".cache/index.sqlite")))
}

private func tree(_ root: URL) throws -> [String: Data] {
    var result = [String: Data]()
    for case let url as URL in try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
    where !url.path.contains("/.cache") {
        if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            result[url.path] = try Data(contentsOf: url)
        }
    }
    return result
}

@Test func passagesAndExcerpts() {
    let document = LocalMeeting.Document(summary: summary, transcript: Transcript(
        engine: "fixture", model: "fixture", created_at: "", segments: Array(repeating: turns, count: 6).flatMap { $0 }))
    let passages = LibraryPassage.passages(title: "Courtyard\ncinema", started: Date(timeIntervalSince1970: 0),
                                           folder: "2026-06-01-1630-courtyard-cinema", document: document,
                                           notes: "# Plan <!-- 0:05 -->\n- [ ] Ask **Lee** about the `rain` plan <!-- 1:02:10 -->\n\nLater")
    #expect(passages.first?.kind == .title && passages.first?.text.hasPrefix("Courtyard cinema\n") == true)
    #expect(passages.filter { $0.kind == .summary }.map(\.text).joined(separator: "\n")
        .contains("Keep the screen low. Use a freestanding frame"))
    #expect(passages.first { $0.kind == .notes }?.text == "Plan\nAsk Lee about the rain plan\nLater")
    let spoken = passages.filter { $0.kind == .transcript }
    #expect(spoken.count > 1 && spoken.first?.segment == 0 && spoken.first?.startMs == 9000)
    #expect(spoken.first?.text.hasPrefix("You: Can we walk through the courtyard setup?") == true)
    var covered = 0
    for passage in spoken {
        #expect(passage.segment == covered)
        covered += passage.text.split(separator: "\n").count
    }
    #expect(covered == 30)

    let spoken2 = "You: nothing here\nSpeaker 1: we fit Eighty chairs in, eighty-one at most\nYou: eighty"
    let excerpt = LibraryHit.excerpt(spoken2, needles: LibraryHit.needles("EIGHTY cha"))
    #expect(excerpt.text == "Speaker 1: we fit Eighty chairs in, eighty-one at most" && excerpt.line == 1)
    #expect(excerpt.ranges.map { String(Array(excerpt.text)[$0]) } == ["Eighty", "cha", "eighty"])
    #expect(LibraryHit.excerpt("Le café était fermé", needles: LibraryHit.needles("cafe ETAIT")).ranges.count == 2)
    let long = String(repeating: "word ", count: 80) + "needle" + String(repeating: " tail", count: 80)
    let trimmed = LibraryHit.excerpt(long, needles: ["need"], width: 60)
    #expect(trimmed.text.hasPrefix("…") && trimmed.text.hasSuffix("…") && trimmed.text.count <= 62)
    #expect(trimmed.ranges.map { String(Array(trimmed.text)[$0]) } == ["need"])
    #expect(LibraryHit.excerpt("plain line\nsecond", needles: ["zebra"]) == ("plain line", [], 0))
    #expect(LibraryHit.excerpt(long, needles: [], width: 20).text.count == 21)
    #expect(LibraryPassage.preview(summary) == "We’re opening the east courtyard for a three-night pilot in June. The first run will pair a short film with a conversation, with space for 80 people under the plane trees.".prefix(160))
    #expect(LibraryPassage.preview("# Only a heading\n---\n") == "")
    #expect(LibraryPassage.Kind.allCases.map { LibraryPassage.Kind(slot: $0.slots.lowerBound) } == LibraryPassage.Kind.allCases)

    #expect(LibraryIndex.expression("  rain   pl ") == "\"rain\"* \"pl\"*")
    #expect(LibraryIndex.expression("we’re \"NEAR\" (x) -- *", any: true) == "\"we’re\"* OR \"NEAR\"* OR \"(x)\"*")
    #expect(LibraryIndex.expression(" \" - * ") == nil)
}

@Test func indexFindsRanksAndKeepsUp() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let cinema = try fixture.add("Courtyard cinema planning", meet: true)
    try fixture.save(Array(repeating: turns, count: 40).flatMap { $0 }, in: cinema)
    try summary.write(to: cinema.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    let signage = try fixture.add("Wayfinding and signage", 3)
    try fixture.save([.init(speaker: "them", start_ms: 1000, end_ms: 4000, text: "The projector café sign needs a new typeface.")], in: signage)
    let empty = try fixture.add("Projector budget", 30)
    for i in 1...40 { _ = try fixture.add("Archive \(i)", 40 + i) }
    let before = try tree(fixture.root)
    var list = try await LocalMeeting.scan(fixture.root)
    let index = try open(fixture)
    #expect(await !index.populated)
    #expect(try await index.sync(list))
    #expect(await index.populated)
    #expect(try await !index.sync(list))
    #expect(try tree(fixture.root) == before)

    let projector = try await index.search("projector")
    #expect(projector.first?.folder == empty.lastPathComponent && projector.first?.kind == .title)
    #expect(Set(projector.map(\.folder)) == Set([empty, cinema, signage].map(\.lastPathComponent)) && projector.count == 3)
    let planned = try #require(projector.first { $0.folder == cinema.lastPathComponent })
    #expect(planned.count > 10 && planned.kind == .summary && planned.snippet.contains("projector availability"))
    #expect(planned.ranges.map { String(Array(planned.snippet)[$0]) } == ["projector"])
    #expect(try await index.previews() == [cinema.lastPathComponent: LibraryPassage.preview(summary)])
    let sign = try #require(projector.first { $0.folder == signage.lastPathComponent })
    #expect(sign.kind == .transcript && sign.segment == 0 && sign.startMs == 1000 && sign.count == 1)
    #expect(sign.snippet == "Them: The projector café sign needs a new typeface.")

    let sight = try await index.search("SIGHT lin")
    #expect(sight.map(\.folder) == [cinema.lastPathComponent] && sight[0].kind == .transcript)
    #expect(sight[0].snippet.hasPrefix("Speaker 2: ") && sight[0].count > 10)
    #expect(sight[0].segment.map { $0 % 5 } == 2)
    #expect(try await index.search("cafe").map(\.folder) == [signage.lastPathComponent])
    #expect(try await index.search("speaker 2").first?.folder == cinema.lastPathComponent)
    #expect(try await index.search("them typeface").count == 1)
    #expect(try await index.search("archive").count == 40)
    let capped = try await index.search("archive", limit: 5)
    #expect(capped.count == 40 && capped.prefix(5).allSatisfy { !$0.snippet.isEmpty } && capped[5].snippet.isEmpty)
    #expect(try await index.search("courtyard zebra").isEmpty)
    #expect(try await index.search(" \" ").isEmpty)
    #expect(try await index.search("AND OR NOT NEAR(").isEmpty)

    let asked = try await index.passages("where does the projector go relative to the tree canopy", any: true, limit: 3)
    #expect(asked.count == 3 && asked.allSatisfy { $0.folder == cinema.lastPathComponent })
    #expect(asked.contains { $0.text.contains("out of the tree canopy") } && asked[0].score >= asked[2].score)
    let inside = try await index.passages("projector", in: signage.lastPathComponent)
    #expect(inside.map(\.folder) == [signage.lastPathComponent])

    try MeetingUserData.update(in: signage) { $0.title = "Zebra crossing" }
    try "- Pick the **zebra** stripe width <!-- 3:10 -->".write(to: signage.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    try FileManager.default.removeItem(at: empty)
    list = try await LocalMeeting.scan(fixture.root)
    #expect(try await index.sync(list, only: [signage.lastPathComponent]))
    let zebra = try await index.search("zebra")
    #expect(zebra.map(\.kind) == [.title] && zebra[0].count == 2)
    #expect(try await index.passages("zebra stripe").first?.snippet == "Pick the zebra stripe width")
    #expect(try await index.search("budget").count == 1)
    #expect(try await index.sync(list))
    #expect(try await index.search("budget").isEmpty)

    let stale = fixture.root.appendingPathComponent(".cache/0ld.sqlite"), recent = fixture.root.appendingPathComponent(".cache/n3w.sqlite-wal")
    for file in [stale, recent] { try Data("other folder".utf8).write(to: file) }
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86_400)], ofItemAtPath: stale.path)
    let reopened = try open(fixture)
    #expect(!FileManager.default.fileExists(atPath: stale.path) && FileManager.default.fileExists(atPath: recent.path))
    #expect(await reopened.populated)
    #expect(try await !reopened.sync(list))
    #expect(try await reopened.search("canopy").count == 1)
    try await reopened.reset()
    #expect(await !reopened.populated)
    #expect(try await reopened.search("canopy").isEmpty)
    #expect(try await reopened.previews().isEmpty)
    #expect(try await reopened.sync(list))
    #expect(try await reopened.search("canopy").count == 1)
    // Rebuilding reads the library again and still writes nothing into it.
    let expected = Set(before.keys.filter { !$0.contains(empty.lastPathComponent) })
        .union([signage.appendingPathComponent("notes.md").path, signage.appendingPathComponent(MeetingSidecar.user).path])
    #expect(try Set(tree(fixture.root).keys) == expected)
}

@Test func removedMeetingsLeaveNoWordsBehind() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let kept = try fixture.add("Lighting review")
    try fixture.save(turns, in: kept)
    let gone = try fixture.add("Board prep", 4)
    let secret = "zeppelinquartz"
    try fixture.save((0..<400).map { .init(speaker: "me", start_ms: $0 * 1000, end_ms: $0 * 1000 + 900, text: "The \(secret) budget line \($0) stays private.") }, in: gone)
    try "## Summary\nAbout the \(secret) budget.".write(to: gone.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    var list = try await LocalMeeting.scan(fixture.root)
    let index = try open(fixture)
    #expect(try await index.sync(list))
    #expect(try await index.search(secret).count == 1)
    func traces() throws -> Int {
        var found = 0
        for suffix in ["", "-wal"] {
            guard let data = FileManager.default.contents(atPath: fixture.root.appendingPathComponent(".cache/index.sqlite\(suffix)").path)
            else { continue }
            var from = data.startIndex
            while let hit = data.range(of: Data(secret.utf8), in: from..<data.endIndex) {
                found += 1
                from = hit.upperBound
            }
        }
        return found
    }
    #expect(try traces() > 400)
    try FileManager.default.removeItem(at: gone)
    list = try await LocalMeeting.scan(fixture.root)
    #expect(try await index.sync(list))
    #expect(try await index.search(secret).isEmpty)
    #expect(try await index.search("canopy").count == 1)
    #expect(try traces() == 0)
}

@Test func indexRecoversAndCancels() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Lighting review")
    try fixture.save(turns, in: dir)
    let list = try await LocalMeeting.scan(fixture.root)
    let cache = fixture.root.appendingPathComponent(".cache", isDirectory: true)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try Data("this is not a database, it is a long line of plain text".utf8).write(to: cache.appendingPathComponent("index.sqlite"))
    let index = try open(fixture)
    #expect(try await index.sync(list))
    #expect(try await index.search("canopy").count == 1)
    #expect(LibraryIndex(at: nil) == nil)
    #expect(LibraryIndex(at: dir.appendingPathComponent("meta.json/nope/index.sqlite")) == nil)
    let a = LibraryIndex.location(for: fixture.root), b = LibraryIndex.location(for: dir)
    #expect(a != nil && a != b && a?.path.hasPrefix(fixture.root.path) == false)

    let stopped = Task { () -> Bool in
        withUnsafeCurrentTask { $0?.cancel() }
        do {
            _ = try await index.sync(list + [LocalMeeting(id: fixture.root.appendingPathComponent("x"), started: Date(), duration: 0, meet: false)])
            return false
        } catch { return error is CancellationError }
    }
    #expect(await stopped.value)
}

@MainActor private func settled(_ library: MeetingLibrary) async throws {
    for _ in 0..<400 where library.loading || library.searching { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!library.loading && !library.searching)
}

@MainActor @Test func librarySearchesThroughTheIndex() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let cinema = try fixture.add("Courtyard cinema planning", meet: true)
    try fixture.save(turns, in: cinema)
    try summary.write(to: cinema.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    let signage = try fixture.add("Wayfinding and signage", 3)
    try fixture.save([.init(speaker: "them", start_ms: 1000, end_ms: 4000, text: "The projector café sign needs a new typeface.")], in: signage)
    let budget = try fixture.add("Projector budget", 30)
    let library = MeetingLibrary(root: fixture.root, index: try open(fixture))
    library.refresh()
    library.query = "projector"
    #expect(library.searching)
    try await settled(library)
    #expect(library.results.first?.id == budget && Set(library.results.map(\.id)) == [budget, cinema, signage])
    #expect(library.matches == [budget: .title, cinema: .summary, signage: .transcript])
    #expect(library.hits[cinema]?.snippet.contains("projector availability") == true)

    library.select(signage, fromSearch: true)
    #expect(library.find == "projector" && library.transcriptVisible && library.landing?.segment == 0)
    library.select(cinema, fromSearch: true)
    #expect(library.find.isEmpty && library.landing?.kind == .summary)
    library.select(signage)
    #expect(library.landing == nil && library.find.isEmpty)

    library.query = "sight canopy"
    try await settled(library)
    #expect(library.results.map(\.id) == [cinema] && library.matches[cinema] == .transcript)
    library.select(cinema, fromSearch: true)
    #expect(library.find == "canopy" && library.landing?.segment == 2 && library.landing?.startMs == 9000)
    library.query = "sight lines"
    try await settled(library)
    library.select(cinema, fromSearch: true)
    #expect(library.find == "sight lines")

    library.rename(signage, to: "Zebra crossing")
    library.query = "zebra"
    try await settled(library)
    #expect(library.results.map(\.title) == ["Zebra crossing"] && library.matches[signage] == .title)
    library.setPinned(signage, true)
    #expect(library.results.map(\.pinned) == [true])
    library.query = "z"
    #expect(!library.searching && library.results.map(\.id) == [signage] && library.hits.isEmpty)
    library.query = "y"
    #expect(library.results.map(\.id) == [cinema] && library.matches[cinema] == .title)

    // An AI title never replaces a name that was typed; it shows at once for a meeting that has none.
    try Data(#"{"title":"Lighting plan"}"#.utf8).write(to: budget.appendingPathComponent(MeetingSidecar.insights))
    library.outputChanged(budget.lastPathComponent)
    library.query = "lighting"
    try await settled(library)
    #expect(library.results.isEmpty)
    library.query = ""
    let unnamed = try fixture.add("", 50)
    library.refresh()
    for _ in 0..<400 where library.results.count != 4 { try await Task.sleep(for: .milliseconds(10)) }
    try Data(#"{"title":"Lighting plan"}"#.utf8).write(to: unnamed.appendingPathComponent(MeetingSidecar.insights))
    library.outputChanged(unnamed.lastPathComponent)
    #expect(library.results.last?.title == "Lighting plan")
    library.query = "lighting"
    try await settled(library)
    #expect(library.results.map(\.title) == ["Lighting plan"])
    library.query = "projector budget"
    try await settled(library)
    #expect(library.results.map(\.id) == [budget])

    library.query = ""
    #expect(library.results.map(\.id) == [signage, cinema, budget, unnamed] && library.hits.isEmpty && !library.searching)
    try FileManager.default.removeItem(at: budget)
    library.refresh()
    for _ in 0..<400 where library.results.count != 3 { try await Task.sleep(for: .milliseconds(10)) }
    library.query = "projector budget"
    try await settled(library)
    #expect(library.results.isEmpty)

    let plain = MeetingLibrary(root: fixture.root, index: nil)
    plain.refresh()
    plain.query = "canopy"
    try await settled(plain)
    #expect(plain.results.map(\.id) == [cinema] && plain.hits.isEmpty && plain.matches[cinema] == .transcript)
    plain.select(cinema, fromSearch: true)
    #expect(plain.find == "canopy" && plain.landing == nil)
}
