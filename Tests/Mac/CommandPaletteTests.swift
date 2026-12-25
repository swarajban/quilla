import Foundation
import Testing
@testable import quill

@Test func titlesMatchByWordStartInitialsAndSubstring() throws {
    func score(_ query: String, _ title: String) -> Int? { TitleMatch.score(query, in: title) }
    #expect(score("", "Anything") == 0)
    #expect(score("zebra", "Weekly studio sync") == nil)
    #expect(score("w", "Weekly studio sync") != nil && score("y", "Weekly studio sync") == nil)
    let prefix = try #require(score("week", "Weekly studio sync"))
    let later = try #require(score("stud", "Weekly studio sync"))
    let inside = try #require(score("eekl", "Weekly studio sync"))
    let initials = try #require(score("wss", "Weekly studio sync"))
    #expect(prefix > later && later > initials && initials > inside)
    #expect(try #require(score("studio", "Weekly studio sync")) > later)
    #expect(try #require(score("sync week", "Weekly studio sync")) > 0)
    #expect(score("sync zebra", "Weekly studio sync") == nil)
    #expect(try #require(score("cafe", "Café review")) == (try #require(score("CAFÉ", "Café review"))))
    #expect(try #require(score("record", "Record meeting")) > (try #require(score("record", "Open Recordings Folder"))))
    #expect(try #require(score("budget", "Budget")) > (try #require(score("budget", "Budget review with a much longer name"))))
}

@MainActor @Test func paletteRunsActionsAndOpensMeetings() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let cinema = try fixture.add("Courtyard cinema planning", meet: true)
    try fixture.save(turns, in: cinema)
    let settings = try fixture.add("Settings walkthrough", 3)
    let budget = try fixture.add("Projector budget", 30)
    let library = MeetingLibrary(root: fixture.root, index: LibraryIndex(at: fixture.root.appendingPathComponent(".cache/index.sqlite")))
    library.refresh()
    for _ in 0..<400 where library.loading { try await Task.sleep(for: .milliseconds(10)) }
    var ran = [String](), recording = false
    let palette = CommandPalette(library: library)
    palette.actions = {
        [PaletteAction(id: "record", title: "Start Recording", symbol: "record.circle", shortcut: "⌘R", keywords: "capture meeting",
                       enabled: { !recording }) { ran.append("record") },
         PaletteAction(id: "stop", title: "Stop Recording", symbol: "stop.circle", enabled: { recording }) { ran.append("stop") },
         PaletteAction(id: "settings", title: "Settings…", symbol: "gearshape", shortcut: "⌘,") { ran.append("settings") }]
    }
    #expect(!palette.isOpen && palette.items.isEmpty)
    palette.open()
    #expect(palette.isOpen && palette.highlighted == 0)
    #expect(palette.items.map(\.title) == ["Courtyard cinema planning", "Settings walkthrough", "Projector budget",
                                           "Start Recording", "Settings…"])
    #expect(palette.items[3].shortcut == "⌘R" && palette.items[0].kind == .meeting && palette.items[0].detail.contains("34 min"))
    palette.move(-1)
    #expect(palette.highlighted == 4)
    palette.move(1)
    #expect(palette.highlighted == 0)

    palette.query = "set"
    #expect(palette.items.map(\.title) == ["Settings…", "Settings walkthrough"] && palette.highlighted == 0)
    palette.query = "settings w"
    #expect(palette.items.map(\.title) == ["Settings walkthrough"])
    palette.query = "capture"
    #expect(palette.items.map(\.id) == ["action.record"])
    palette.run()
    #expect(ran == ["record"] && !palette.isOpen)
    recording = true
    palette.open()
    palette.query = "rec"
    #expect(palette.items.map(\.title) == ["Stop Recording"])

    palette.query = "proj"
    #expect(palette.items.map(\.title) == ["Projector budget"])
    for _ in 0..<300 where palette.items.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(palette.items.map(\.kind) == [.meeting, .mention] && palette.items[1].meeting == cinema)
    #expect(palette.items[1].detail.contains("projector") && palette.items[1].symbol == "waveform")
    palette.move(1)
    palette.run()
    #expect(library.selection == cinema && library.find == "proj" && library.transcriptVisible && library.query == "proj")
    #expect(library.landing?.segment == 2 && !palette.isOpen)

    var renames = [String]()
    library.titleChanged = { renames.append("\($0.lastPathComponent): \($1)") }
    library.rename(budget, to: "Projector budget")
    library.rename(budget, to: "Lamp budget")
    library.rename(budget, to: "Lamp budget ")
    library.setPinned(budget, true)
    library.rename(budget, to: "")
    library.rename(fixture.root.appendingPathComponent("missing"), to: "Nothing")
    #expect(renames == ["\(budget.lastPathComponent): Lamp budget", "\(budget.lastPathComponent): Projector budget"])
    library.setPinned(budget, false)
    library.readOnly = true
    library.rename(budget, to: "Never written")
    library.setPinned(budget, true)
    library.trash(budget)
    #expect(library.failure?.contains("read-only") == true && renames.count == 2)
    #expect(library.trashBlocker(try #require(library.results.last)) != nil)
    #expect(MeetingSidecar.missing(MeetingSidecar.user, in: budget) && FileManager.default.fileExists(atPath: budget.path))
    library.readOnly = false
    library.failure = nil

    library.query = ""
    palette.open()
    palette.query = "budget"
    palette.run(palette.items.first)
    #expect(library.selection == budget && library.find.isEmpty && library.landing == nil)
    palette.toggle()
    palette.query = "zzzz"
    #expect(palette.items.isEmpty)
    palette.run()
    #expect(palette.isOpen)
    palette.toggle()
    #expect(!palette.isOpen && settings != budget)
}
