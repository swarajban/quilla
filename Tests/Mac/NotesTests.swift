import Foundation
import Testing
@testable import quill

private func folder() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    return dir
}

private func contents(_ dir: URL, _ name: String = MeetingNotes.fileName) -> String? {
    try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
}

@Test func notesFileKeepsMarkdownAndLineTimes() {
    let file = """
        # Courtyard pilot <!-- 0:05 -->
        - Three nights in June, 80 seats <!-- 12:34 -->
        - Ask Lee about the rain plan <!-- 1:02:10 -->

        ```sh
        echo hi <!-- 0:09 -->
        ```
        Added later
        A comment of my own <!-- todo -->
          <!-- 0:30 -->

        """
    let notes = MeetingNotes(file: file)
    #expect(notes.lines.map(\.at) == [5, 754, 3730, nil, nil, nil, nil, nil, nil, nil])
    #expect(notes.lines[1].text == "- Three nights in June, 80 seats")
    #expect(notes.lines[5].text == "echo hi <!-- 0:09 -->")
    #expect(notes.lines[8].text == "A comment of my own <!-- todo -->")
    #expect(notes.text.hasPrefix("# Courtyard pilot\n- Three nights"))
    #expect(notes.prompt.hasPrefix("[0:05] # Courtyard pilot\n[12:34] - Three nights in June, 80 seats\n[1:02:10] - Ask Lee"))
    #expect(notes.prompt.contains("\nAdded later\n"))
    let rewritten = MeetingNotes(file: notes.file)
    #expect(rewritten.lines.dropLast() == notes.lines.dropLast() && rewritten.lines.last?.at == nil)
    #expect(MeetingNotes(file: "").isEmpty && MeetingNotes(file: " \n\n").file.isEmpty)
    #expect(MeetingNotes(file: "one\r\ntwo <!-- 0:07 -->\r\n").lines == [.init(text: "one"), .init(text: "two", at: 7)])
    #expect(MeetingNotes(file: "a <!-- 1:60 -->\nb <!-- 1:2 -->\nc <!--0:05-->").lines.allSatisfy { $0.at == nil })
    // Comments of the user's own that only look like a time are kept as typed.
    for own in ["a\n<!-- 0:05 -->\nb\n", "long <!-- 100:00 -->\n", "padded <!-- 01:05 -->\n", "tight<!-- 0:05 -->\n", "hour <!-- 1:5:00 -->\n"] {
        let notes = MeetingNotes(file: own)
        #expect(notes.lines.allSatisfy { $0.at == nil } && notes.file == own)
    }
    #expect(MeetingNotes.clock(59) == "0:59" && MeetingNotes.clock(3600) == "1:00:00" && MeetingNotes.clock(36125) == "10:02:05")
}

@Test func notesRoundTripThroughTheFile() {
    var random = SystemRandomNumberGenerator()
    let pieces = ["", "  ", "- item", "# Title", "plain words", "```", "~~~~", "```swift", "code <!-- 0:01 -->", "1. one", "```not` a fence"]
    for _ in 0..<500 {
        var notes = MeetingNotes(lines: [])
        for _ in 0..<Int.random(in: 1...12, using: &random) {
            notes.lines.append(.init(text: pieces.randomElement(using: &random)!))
        }
        let file = notes.file
        let parsed = MeetingNotes(file: file)
        if !notes.isEmpty {
            #expect(parsed.file == file)
            #expect(parsed.text == notes.text || notes.text.contains("<!-- 0:01 -->"))
        }
        var typed = MeetingNotes()
        typed.update(text: notes.text, at: Int.random(in: 0...40000, using: &random))
        #expect(typed.text == notes.text)
        let saved = MeetingNotes(file: typed.file)
        #expect(typed.isEmpty || saved.text == typed.text)
        #expect(typed.isEmpty || saved.file == typed.file)
    }
}

@Test func editsKeepTheTimeEachLineWasStarted() {
    var notes = MeetingNotes()
    notes.update(text: "A", at: 10)
    notes.update(text: "Agenda", at: 14)
    #expect(notes.lines == [.init(text: "Agenda", at: 10)])
    notes.update(text: "Agenda\n", at: 20)
    #expect(notes.lines.map(\.at) == [10, nil])
    notes.update(text: "Agenda\n- seats", at: 25)
    notes.update(text: "Agenda\n- seats\n- rain plan", at: 40)
    #expect(notes.lines.map(\.at) == [10, 25, 40])
    notes.update(text: "Agenda\n- se\nats\n- rain plan", at: 55)
    #expect(notes.lines.map(\.at) == [10, 25, 55, 40])
    notes.update(text: "Agenda\n- seats\n- rain plan", at: 60)
    #expect(notes.lines.map(\.at) == [10, 25, 40])
    notes.update(text: "Agenda\n- rain plan", at: 70)
    #expect(notes.lines == [.init(text: "Agenda", at: 10), .init(text: "- rain plan", at: 40)])
    notes.update(text: "Intro\nAgenda\n- rain plan\npasted one\npasted two", at: 80)
    #expect(notes.lines.map(\.at) == [80, 10, 40, 80, 80])
    notes.update(text: "Intro\nAgenda\n- rain plan\npasted one\npasted two\nafter the meeting", at: nil)
    #expect(notes.lines.last == .init(text: "after the meeting"))
    notes.update(text: "Intro\nAgenda\n- rain plan!\npasted one\npasted two\nafter the meeting", at: nil)
    #expect(notes.lines[2] == .init(text: "- rain plan!", at: 40))
    notes.update(text: "", at: 90)
    #expect(notes.lines == [.init(text: "")] && notes.file.isEmpty)
    #expect(notes.file.isEmpty)
    notes.update(text: "same\nsame\nsame", at: 1)
    notes.update(text: "same\nsame\nsame\nsame", at: 2)
    #expect(notes.lines.map(\.at).sorted { ($0 ?? 0) < ($1 ?? 0) } == [1, 1, 1, 2])
}

@Test func returnContinuesLists() {
    #expect(MeetingNotes.continuation(after: "- seats") == .next("- "))
    #expect(MeetingNotes.continuation(after: "  * seats") == .next("  * "))
    #expect(MeetingNotes.continuation(after: "- [x] booked") == .next("- [ ] "))
    #expect(MeetingNotes.continuation(after: "9. ninth") == .next("10. "))
    #expect(MeetingNotes.continuation(after: "2) second") == .next("3) "))
    #expect(MeetingNotes.continuation(after: "- ") == .end)
    #expect(MeetingNotes.continuation(after: "\t- [ ] ") == .end)
    #expect(MeetingNotes.continuation(after: "3. ") == .end)
    for line in ["", "plain", "---", "-no space", "2026 plan", "1.5 hours", "# Title", "**bold**"] {
        #expect(MeetingNotes.continuation(after: line) == nil)
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func notesAreSavedWholeAndOnlyWhenTyped() async throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = NotesStore.store(for: dir)
    #expect(NotesStore.store(for: dir) === store)
    store.flush()
    store.edit("")
    store.edit("   ")
    store.flush()
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    #expect(MeetingNotes.read(in: dir) == nil)

    let start = Date()
    store.origin = start.addingTimeInterval(-754)
    store.edit("- Rain plan", now: start)
    #expect(contents(dir) == nil)
    let save = try #require(store.pending)
    await save.value
    #expect(store.pending == nil)
    #expect(contents(dir) == "- Rain plan <!-- 12:34 -->\n")
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [MeetingNotes.fileName])

    store.edit("- Rain plan\n- Seats", now: start.addingTimeInterval(1))
    store.edit("- Rain plan\n- Seats for 80", now: start.addingTimeInterval(4))
    #expect(contents(dir) == "- Rain plan <!-- 12:34 -->\n")
    store.edit("- Rain plan\n- Seats for 80!", now: start.addingTimeInterval(6.5))
    #expect(contents(dir) == "- Rain plan <!-- 12:34 -->\n- Seats for 80! <!-- 12:35 -->\n")

    store.origin = nil
    store.edit("- Rain plan\n- Seats for 80!\nFollow up", now: start.addingTimeInterval(9))
    NotesStore.flushAll()
    #expect(contents(dir) == "- Rain plan <!-- 12:34 -->\n- Seats for 80! <!-- 12:35 -->\nFollow up\n")
    // An edit still waiting to be saved survives the views letting go of the store.
    let other = try folder()
    defer { try? FileManager.default.removeItem(at: other) }
    var closing: NotesStore? = NotesStore.store(for: other)
    closing?.edit("typed just before the window closed")
    let closingSave = try #require(closing?.pending)
    closing = nil
    await closingSave.value
    #expect(contents(other) == "typed just before the window closed\n")
    #expect(MeetingNotes.read(in: dir)?.prompt == "[12:34] - Rain plan\n[12:35] - Seats for 80!\nFollow up")
    #expect(!store.saveFailed)
}

@MainActor @Test func notesChangedElsewhereAreSetAsideNotLost() throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent(MeetingNotes.fileName)
    try "From the meeting <!-- 0:10 -->\n".write(to: url, atomically: true, encoding: .utf8)
    let store = NotesStore(dir: dir)
    #expect(store.notes.lines == [.init(text: "From the meeting", at: 10)])

    try "Edited in another app\n".write(to: url, atomically: true, encoding: .utf8)
    store.reload()
    #expect(store.notes.text == "Edited in another app")

    store.edit("Edited in another app\nand here")
    try "Changed again elsewhere\n".write(to: url, atomically: true, encoding: .utf8)
    store.reload()
    #expect(store.notes.text == "Edited in another app\nand here")
    store.flush()
    #expect(contents(dir) == "Edited in another app\nand here\n")
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    #expect(names.count == 2 && names[0].hasPrefix("notes.external-") && names[0].hasSuffix(".md"))
    #expect(contents(dir, names[0]) == "Changed again elsewhere\n")

    store.edit("")
    store.flush()
    #expect(contents(dir) == "")
    try FileManager.default.removeItem(at: url)
    store.edit("typed after the file was removed")
    store.flush()
    #expect(contents(dir) == "typed after the file was removed\n")
}

@MainActor @Test func unreadableNotesAreLeftAlone() throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent(MeetingNotes.fileName)
    let elsewhere = dir.appendingPathComponent("elsewhere.md")
    try "Private file elsewhere\n".write(to: elsewhere, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: elsewhere)
    let linked = NotesStore(dir: dir)
    #expect(linked.unavailable && linked.notes.isEmpty && MeetingNotes.read(in: dir) == nil)
    linked.edit("typed")
    linked.flush()
    #expect(contents(dir, "elsewhere.md") == "Private file elsewhere\n")
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == elsewhere.path)

    try FileManager.default.removeItem(at: url)
    try Data(repeating: 0x61, count: MeetingNotes.limit + 1).write(to: url)
    let large = NotesStore(dir: dir)
    #expect(large.unavailable && MeetingNotes.read(in: dir) == nil)
    large.edit("typed")
    large.flush()
    #expect(try Data(contentsOf: url).count == MeetingNotes.limit + 1)

    // Notes that outgrow the limit keep their last saved version and can
    // still be opened; nothing over the limit is ever written.
    try FileManager.default.removeItem(at: url)
    let growing = NotesStore(dir: dir)
    let nearly = String(repeating: "a", count: MeetingNotes.limit - 10)
    func saved() -> Int { (try? Data(contentsOf: url))?.count ?? -1 }
    growing.edit(nearly)
    growing.flush()
    #expect(!growing.tooLong && saved() == MeetingNotes.limit - 9)
    growing.edit(nearly + String(repeating: "b", count: 40))
    growing.flush()
    #expect(growing.tooLong && saved() == MeetingNotes.limit - 9)
    #expect(MeetingNotes.read(in: dir)?.text == nearly && !NotesStore(dir: dir).unavailable)
    growing.edit(nearly)
    growing.edit(nearly + "c")
    growing.flush()
    #expect(!growing.tooLong && MeetingNotes.read(in: dir)?.text == nearly + "c")

    try FileManager.default.removeItem(at: url)
    let gone = NotesStore(dir: dir.appendingPathComponent("missing", isDirectory: true))
    gone.edit("typed into a folder that was removed")
    gone.flush()
    #expect(gone.saveFailed && !FileManager.default.fileExists(atPath: gone.dir.path))
}
