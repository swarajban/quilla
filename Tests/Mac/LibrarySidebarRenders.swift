import AppKit
import SwiftUI
import Testing
@testable import quill

/// Renders the sidebar's states on a hosted Mac from synthetic meetings. Skipped without `QUILL_RENDER_DIR`.
@MainActor @Test func sidebarRenders() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    func meeting(_ title: String, _ hours: Int, _ minutes: Int, meet: Bool = false, notes: String? = nil) throws -> URL {
        let dir = try fixture.add(title, hours, minutes, meet: meet)
        if let notes {
            try "## Summary\n\(notes)\n".write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        }
        return dir
    }
    let cinema = try meeting("Courtyard cinema planning", 0, 34, meet: true)
    try fixture.save(turns, in: cinema)
    try summary.write(to: cinema.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    let signage = try meeting("Wayfinding and signage", 3, 22, notes: "Agreed the brass arrows stay; the projector room gets a new door sign.")
    _ = try meeting("", 6, 48, meet: true, notes: "Walked through the lighting rig and the projector mount for the east wall.")
    let weekly = try meeting("Weekly studio sync", 22, 45, notes: "Three poster directions reviewed. Lee will tighten the second one.")
    try Data(#"{"action_items":[{"text":"Send the print quote to the studio","owner":"You","mine":true,"due":"Friday"},{"text":"Tighten the second poster direction","owner":"Lee"}]}"#.utf8)
        .write(to: weekly.appendingPathComponent(MeetingSidecar.insights))
    let walkthrough = try meeting("Exhibition walkthrough", 27, 58, meet: true)
    _ = try meeting("Poster series critique", 24 * 3, 36, notes: "The serif option reads best from across the courtyard.")
    _ = try meeting("Field notes waterfront", 24 * 5, 28)
    _ = try meeting("Summer programme review", 24 * 12, 62, notes: "June is confirmed; July depends on the gallery schedule.")
    let materials = try meeting("Materials library", 24 * 45, 12, notes: "Catalogue the oak and brass samples before the move.")
    _ = try meeting("Volunteer briefing", 24 * 400, 40)
    for (name, files) in [("2026-11-02-0915-lost-recording", ["mic.caf", "system.caf"]), ("2026-10-19-1400", ["mic.caf"])] {
        let lost = fixture.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: lost, withIntermediateDirectories: false)
        for file in files {
            let url = lost.appendingPathComponent(file)
            try Data("synthetic".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: url.path)
        }
    }
    try MeetingUserData.update(in: materials) { $0.pinned = true }
    try MeetingUserData.update(in: walkthrough) { $0.title = "Exhibition walkthrough with the lighting team" }

    let library = MeetingLibrary(root: fixture.root, index: LibraryIndex(at: fixture.root.appendingPathComponent(".cache/index.sqlite")))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 800),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    let palette = CommandPalette(library: library)
    palette.actions = {
        [PaletteAction(id: "record", title: "Start Recording", symbol: "record.circle", shortcut: "⌘R", run: {}),
         PaletteAction(id: "search", title: "Search Meetings", symbol: "magnifyingglass", shortcut: "⇧⌘F", run: {}),
         PaletteAction(id: "pin", title: "Pin Meeting", symbol: "pin", shortcut: "⇧⌘P", run: {}),
         PaletteAction(id: "settings", title: "Settings…", symbol: "gearshape", shortcut: "⌘,", run: {})]
    }
    let view = NSHostingView(rootView: LibraryView(library: library, palette: palette))
    view.sizingOptions = []
    window.contentView = view
    window.orderFront(nil)
    defer { window.close() }
    func settle(_ ready: () -> Bool) async throws {
        for _ in 0..<300 where !ready() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready())
    }
    func render(_ name: String) async throws {
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(NSSize(width: 1120, height: 800))
            try await Task.sleep(for: .milliseconds(450))
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("sidebar-\(name)-\(dark ? "dark" : "light").png"))
        }
    }

    library.refresh()
    try await settle { !library.loading && library.document != nil && library.previews.count == 7 }
    #expect(library.sections.map(\.title).prefix(5) == ["Pinned", "Today", "Yesterday", "Previous 7 Days", "Previous 30 Days"])
    #expect(library.selection == cinema && library.results.first?.id == materials)
    try await settle { library.unlisted.count == 2 }
    #expect(library.unlisted.map(\.audio.count) == [2, 1] && library.results.count == 10)
    try await render("grouped")
    let sheet = NSHostingView(rootView: UnlistedRecordings(library: library))
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    panel.contentView = sheet
    panel.setContentSize(sheet.fittingSize)
    panel.orderFront(nil)
    for dark in [false, true] {
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(300))
        sheet.layoutSubtreeIfNeeded()
        sheet.displayIfNeeded()
        let bitmap = try #require(sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds))
        sheet.cacheDisplay(in: sheet.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("sidebar-unlisted-\(dark ? "dark" : "light").png"))
    }
    panel.orderOut(nil)

    library.query = "projector"
    try await settle { !library.searching }
    #expect(library.results.count == 3 && library.hits[signage]?.snippet.contains("projector room") == true)
    try await render("search")
    library.query = "sight lines"
    try await settle { !library.searching }
    library.openFirstResult()
    try await settle { library.document?.hasTranscript == true }
    #expect(library.selection == cinema && library.find == "sight lines" && library.landing?.segment == 2)
    try await render("search-transcript")
    library.query = "zeppelin"
    try await settle { !library.searching }
    #expect(library.sections.isEmpty)
    try await render("search-empty")

    library.query = ""
    library.select(signage)
    library.renaming = signage
    try await settle { library.document != nil }
    try await render("rename")
    library.rename(signage, to: "Signage sign-off")
    library.renaming = nil
    #expect(library.selected?.title == "Signage sign-off")

    try await settle { library.actionItems.count == 5 }
    library.setDone(library.actionItems[1], true)
    library.showingActions = true
    #expect(library.actionItems.map(\.done) == [false, true, false, false, false] && library.actionItems[3].mine)
    try await render("actions")
    library.setDone(library.actionItems[1], false)
    library.select(cinema)
    #expect(!library.showingActions && MeetingSidecar.missing(MeetingSidecar.user, in: cinema))

    palette.open()
    #expect(palette.items.count == 9)
    try await render("palette")
    palette.query = "proj"
    try await settle { palette.items.contains { $0.kind == .mention } }
    palette.move(1)
    try await render("palette-search")
    palette.query = "pin"
    #expect(palette.items.map(\.title) == ["Pin Meeting"])
    palette.close()

    let hit = LibraryHit(folder: "x", kind: .summary, snippet: "the projector room", ranges: [4..<8, 14..<18], text: "",
                         segment: nil, startMs: nil, score: 1)
    #expect(String(hit.marked.characters) == hit.snippet && hit.marked.runs.count == 4)
    let odd = LibraryHit(folder: "x", kind: .summary, snippet: "short", ranges: [3..<9, 1..<2], text: "", segment: nil,
                         startMs: nil, score: 1)
    #expect(String(odd.marked.characters) == "short")
}
