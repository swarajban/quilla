import AppKit
import SwiftUI
import Testing
@testable import quill

@MainActor private func eventually(_ seconds: Double = 5, _ ready: () -> Bool) async throws {
    for _ in 0..<Int(seconds * 40) {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(ready())
}

/// Drives the Ask panel in a real library window against a scripted provider
/// and writes the renders the hosted Mac job uploads. Synthetic content only.
@MainActor @Test func askPanelInTheLibraryWindow() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let state = FileManager.default.temporaryDirectory.appendingPathComponent("ask-state-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: state) }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

    func pin(_ dir: URL, transcription: String, summary: String) throws {
        let url = dir.appendingPathComponent("meta.json")
        var meta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        meta["transcription_policy"] = transcription
        meta["summary_destination"] = summary
        try JSONSerialization.data(withJSONObject: meta).write(to: url)
    }
    let courtyard = try fixture.add("Courtyard cinema planning", meet: true)
    try fixture.save(turns, in: courtyard)
    try summary.write(to: courtyard.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    try pin(courtyard, transcription: "xai", summary: "anthropic")
    let signage = try fixture.add("Wayfinding and signage", 3, 22)
    try fixture.save([
        .init(speaker: "me", start_ms: 4_000, end_ms: 9_000, text: "Where do the courtyard signs go on screening nights?"),
        .init(speaker: "Speaker 1", start_ms: 11_000, end_ms: 19_000,
              text: "Two at the gate and one by the garden path, all printed by Friday.", voice: 1),
    ], in: signage)
    try pin(signage, transcription: "xai", summary: "anthropic")
    let offRecord = try fixture.add("Budget one to one", 5, 30)
    try fixture.save(turns, in: offRecord)
    try pin(offRecord, transcription: "recordOnly", summary: "disabled")
    let older = try fixture.add("Weekly studio sync", 7, 45)
    try fixture.save(turns, in: older)

    let library = MeetingLibrary(root: fixture.root)
    let center = AskCenter.shared(for: library)
    #expect(AskCenter.shared(for: library) === center)
    let script = AskScript(
        .reply("""
        Two things were settled:

        - The **first two rows** are held for accessible seating [T4].
        - The screen goes along the brick wall, which leaves room for eighty chairs and a wide aisle [T2].

        Doors open forty-five minutes before the film, which starts at dusk [T5]. An invented turn [T40] is dropped.
        """))
    center.environment = AskEnvironment(state: { .ready(.anthropic, model: "claude-sonnet-5") },
                                        answerer: { _, _ in script }, pause: { _ in })
    center.libraryStore = AskStore(url: state.appendingPathComponent("library.json"), privately: true)
    let included = AskSettings.Words()
    center.olderMeetings = ({ included.all.last.flatMap { $0.isEmpty ? nil : $0 } }, { included.add($0 ?? "") })

    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let view = NSHostingView(rootView: LibraryView(library: library))
    view.sizingOptions = []
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    func render(_ name: String, dark: Bool = false, size: NSSize = NSSize(width: 1180, height: 800)) async throws {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(size)
        try await Task.sleep(for: .milliseconds(450))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }

    library.refresh()
    try await eventually { library.selection == courtyard && library.document != nil }
    #expect(!center.visible)
    try await render("ask-button")
    center.show()
    try await render("ask-empty")
    try await render("ask-empty-dark", dark: true)

    // One meeting: the answer streams in, invalid citations are dropped, and it is saved beside the meeting.
    let thread = center.thread(for: try #require(library.selected))
    #expect(center.thread(for: try #require(library.selected)) === thread && thread.access == .allowed(pinned: true))
    thread.ask("What did we decide about seating?")
    try await eventually { thread.chat.exchanges.count == 1 }
    #expect(thread.chat.exchanges[0].citations.map(\.turn) == [4, 2, 5])
    #expect(FileManager.default.fileExists(atPath: courtyard.appendingPathComponent("chat.json").path))
    #expect(script.sent.count == 1 && script.sent[0].messages.last?.text.contains("Meeting: Courtyard cinema planning") == true)
    try await render("ask-answer")
    try await render("ask-answer-dark", dark: true)

    // Following a citation shows the transcript and names the turn for the reader to mark.
    library.showTranscript = false
    library.showNotes = true
    center.open(AskRef(turn: 4), startMs: 41_000, sources: [], from: courtyard)
    #expect(library.transcriptVisible && library.find.isEmpty)
    #expect(center.cited { turns.map(\.start_ms) } == 3)
    try await eventually { !library.showNotes && library.player.spotlight == 3 }
    try await render("ask-citation")
    center.landed()
    try await eventually(6) { center.cited { turns.map(\.start_ms) } == nil }

    // The whole library: nothing is sent until the disclosure is confirmed, and excluded meetings stay out.
    center.scope = .library
    let everything = center.libraryThread()
    everything.ask("Where do the courtyard signs go, and what was settled about seating?")
    try await eventually { if case .confirming = everything.phase { true } else { false } }
    guard case .confirming(let disclosure) = everything.phase else { return }
    #expect(script.sent.count == 1)
    #expect(disclosure.searched == 2 && disclosure.older == 1 && disclosure.excluded == ["recorded with transcription off": 1])
    #expect(Set(disclosure.sources.map(\.folder)) == [courtyard.lastPathComponent, signage.lastPathComponent])
    try await render("ask-library-confirm")
    try await render("ask-library-confirm-dark", dark: true)
    let signs = try #require(disclosure.sources.first { $0.folder == signage.lastPathComponent }).number
    let seats = try #require(disclosure.sources.first { $0.folder == courtyard.lastPathComponent }).number
    script.then(.reply("Signs go **at the gate and by the garden path**, printed by Friday [M\(signs).T2]. Seating was settled in the planning meeting: the first two rows are held [M\(seats).T4]."))
    everything.confirm()
    try await eventually { everything.chat.exchanges.count == 1 }
    #expect(script.sent.count == 2 && script.sent[1].meetings.count == 2)
    #expect(!FileManager.default.fileExists(atPath: signage.appendingPathComponent("chat.json").path))
    try await render("ask-library-answer")

    // A library citation opens its meeting at the cited turn.
    let exchange = everything.chat.exchanges[0]
    #expect(exchange.citations.map(\.turn) == [2, 4])
    let cited = try #require(exchange.citations.first)
    let source = try #require(exchange.sources?.first { $0.number == cited.meeting })
    center.open(cited.ref, startMs: cited.start_ms, sources: exchange.sources ?? [], from: nil)
    #expect(library.selection?.lastPathComponent == source.folder && library.transcriptVisible)
    try await eventually { library.player.spotlight == 1 }
    try await render("ask-library-citation")

    // A meeting whose policy forbids sending text explains itself and offers no composer.
    center.scope = .meeting
    library.select(offRecord)
    try await eventually { library.document != nil }
    #expect(center.thread(for: try #require(library.selected)).access == .refused(.recordOnly))
    try await render("ask-excluded")
    library.select(older)
    try await eventually { library.document != nil }
    let legacy = center.thread(for: try #require(library.selected))
    #expect(legacy.access == .needsConsent(.init(dir: older, kind: .text, provider: "anthropic")))
    try await render("ask-older-dark", dark: true)
    legacy.allow()
    #expect(legacy.access == .allowed(pinned: false) && MeetingPolicy.consented(.text, for: older, provider: "anthropic"))
    #expect(script.sent.count == 2)

    // In a small window the panel covers the reader instead of squeezing it.
    library.select(courtyard)
    try await eventually { library.document != nil }
    try await render("ask-small", size: NSSize(width: 800, height: 540))
    #expect(center.covering)
    center.open(AskRef(turn: 2), startMs: 18_600, sources: [], from: courtyard)
    #expect(!center.visible)
    try await render("ask-closed")
    #expect(!center.covering)

    // ⌘J toggles the panel. Reported, not required: key routing depends on the hosted window being key.
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    try await Task.sleep(for: .milliseconds(300))
    let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: "j",
                                            charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
    withKnownIssue("⌘J did not toggle Ask in the hosted window", isIntermittent: true) {
        #expect(window.performKeyEquivalent(with: key) && center.visible)
    }
}
