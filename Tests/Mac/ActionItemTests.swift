import Foundation
import Testing
@testable import quill

@Test func actionItemsComeFromInsightsOrTheSummary() throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning")
    let parsed = ActionItem.read(in: dir, summary: summary)
    #expect(parsed.map(\.owner) == ["Ari", "Lee", "Jo"] && parsed.allSatisfy { !$0.mine && !$0.done && $0.due == nil })
    #expect(parsed.first?.text == "Ari will confirm projector availability and run a sound check on Thursday.")

    let styles = """
        ## Decisions
        - **Keep** the screen low
        ## Action items
        - **You**: send the draft ledger spec (due Tuesday)
        - **Priya**: book the cold room test
          - nested detail that is not its own item
        - [x] Order the brass arrows
        * Call the gallery about the *rain plan* (Due end of Q3)
        Not a bullet
        -
        ## Open questions
        - Do the scanners work in the cold room?
        """
    let items = ActionItem.parse(styles)
    #expect(items.map(\.text) == ["send the draft ledger spec", "book the cold room test", "Order the brass arrows",
                                 "Call the gallery about the *rain plan*"])
    #expect(items.map(\.owner) == ["You", "Priya", nil, nil] && items.map(\.mine) == [true, false, false, false])
    #expect(items.map(\.due) == ["Tuesday", nil, nil, "end of Q3"] && items.map(\.done) == [false, false, true, false])
    #expect(ActionItem.parse("## Summary\n- not an action\n\n### NEXT STEPS:\n- Ship it").map(\.text) == ["Ship it"])
    #expect(ActionItem.parse("").isEmpty && ActionItem.parse("## Action items\nNone.").isEmpty)
    #expect(ActionItem.key("  Send the DRAFT — ledger spéc! ") == "send the draft ledger spec")

    let insights = #"{"version":1,"title":"Pilot","action_items":[{"text":"Send the draft ledger sync spec","owner":"You","mine":true,"due":"Tuesday"},{"text":"Book the cold room test","mine":false},{"owner":"Nobody"},"junk",{"text":"  "}]}"#
    try Data(insights.utf8).write(to: dir.appendingPathComponent(MeetingSidecar.insights))
    let listed = ActionItem.read(in: dir, summary: summary)
    #expect(listed.map(\.text) == ["Send the draft ledger sync spec", "Book the cold room test"])
    #expect(listed[0].mine && listed[0].owner == "You" && listed[0].due == "Tuesday" && listed[1].owner == nil)
    try Data(#"{"title":"Pilot","action_items":[]}"#.utf8).write(to: dir.appendingPathComponent(MeetingSidecar.insights))
    #expect(ActionItem.read(in: dir, summary: summary).isEmpty)
    try Data(#"{"title":"Pilot"}"#.utf8).write(to: dir.appendingPathComponent(MeetingSidecar.insights))
    #expect(ActionItem.read(in: dir, summary: summary).count == 3)
}

@Test func actionItemsKeepDistinctOwnersAndCompletedSourceState() throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Planning")
    let long = String(repeating: "a", count: 230)
    let markdown = "## Action items\n- [x] **Lee**: Book room\n- **Ari**: Book room\n- **Ari**: Book room\n- \(long)b\n- \(long)c"
    let items = ActionItem.read(in: dir, summary: markdown)
    #expect(items.count == 4 && Set(items.map(\.id)).count == 4)
    let cached = try JSONDecoder().decode([ActionItem].self, from: JSONEncoder().encode(items))
    #expect(cached == items && cached.first?.done == true)
    try Data(#"{"recordingRevision":"00000000-0000-0000-0000-000000000001","action_items":[]}"#.utf8)
        .write(to: dir.appendingPathComponent(MeetingSidecar.insights))
    #expect(ActionItem.read(in: dir, summary: markdown) == items)
    #expect(ActionItem.read(in: dir, summary: "").isEmpty)
}

@MainActor @Test func actionItemsAcrossTheLibrary() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let cinema = try fixture.add("Courtyard cinema planning")
    try summary.write(to: cinema.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    let pilot = try fixture.add("Harbor pilot", 30)
    try "## Summary\nGoing well.\n".write(to: pilot.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    try Data(#"{"action_items":[{"text":"Send the draft ledger sync spec","owner":"You","mine":true,"due":"Tuesday"}]}"#.utf8)
        .write(to: pilot.appendingPathComponent(MeetingSidecar.insights))
    _ = try fixture.add("No summary", 60)
    let before = try FileManager.default.contentsOfDirectory(atPath: cinema.path).sorted()
    let library = MeetingLibrary(root: fixture.root, index: LibraryIndex(at: fixture.root.appendingPathComponent(".cache/index.sqlite")))
    func settle(_ ready: () -> Bool) async throws {
        for _ in 0..<400 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(ready())
    }
    library.refresh()
    try await settle { !library.loading && library.indexing == 0 && library.actionItems.count == 4 }
    #expect(library.actionItems.map(\.folder) == [cinema, cinema, cinema, pilot].map(\.lastPathComponent))
    #expect(library.actionItems.last?.mine == true && library.actionItems.allSatisfy { !$0.done })
    #expect(try FileManager.default.contentsOfDirectory(atPath: cinema.path).sorted() == before)

    library.showingActions = true
    let lee = library.actionItems[1]
    library.setDone(lee, true)
    #expect(library.actionItems.map(\.done) == [false, true, false, false] && library.failure == nil && library.showingActions)
    #expect(MeetingUserData.read(in: cinema) == MeetingUserData(done: [lee.key]))
    #expect(try String(contentsOf: cinema.appendingPathComponent("summary.md"), encoding: .utf8) == summary)
    library.setPinned(cinema, true)
    library.rename(cinema, to: "Cinema")
    #expect(MeetingUserData.read(in: cinema) == MeetingUserData(title: "Cinema", pinned: true, done: [lee.key]))
    library.readOnly = true
    library.setDone(library.actionItems[0], true)
    #expect(library.actionItems[0].done == false && library.failure != nil)
    library.readOnly = false
    library.failure = nil

    // A second launch reads the ticks back; opening a meeting leaves the list.
    let again = MeetingLibrary(root: fixture.root, index: LibraryIndex(at: fixture.root.appendingPathComponent(".cache/index.sqlite")))
    again.refresh()
    try await settle { !again.loading && again.indexing == 0 && again.actionItems.count == 4 }
    #expect(again.actionItems.map(\.done) == [false, true, false, false])
    again.showingActions = true
    again.select(pilot)
    #expect(!again.showingActions)
    again.setDone(lee, false)
    again.setPinned(cinema, false)
    again.rename(cinema, to: "")
    #expect(again.actionItems.allSatisfy { !$0.done } && MeetingSidecar.missing(MeetingSidecar.user, in: cinema))

    // A regenerated summary replaces its items; a removed meeting takes its items with it.
    try Data(#"{"action_items":[{"text":"Confirm the projector"}]}"#.utf8).write(to: cinema.appendingPathComponent(MeetingSidecar.insights))
    again.outputChanged(cinema.lastPathComponent)
    try await settle { again.indexing == 0 && again.actionItems.count == 2 }
    #expect(again.actionItems.map(\.text) == ["Confirm the projector", "Send the draft ledger sync spec"])
    again.showingActions = true
    again.recycle = { try FileManager.default.removeItem(at: $0) }
    again.trash(cinema)
    again.trash(pilot)
    #expect(again.actionItems.isEmpty && !again.showingActions)
}
