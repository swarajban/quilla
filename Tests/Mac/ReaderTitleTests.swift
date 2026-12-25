import AppKit
import SwiftUI
import Testing
@testable import quill

@MainActor @Test func readerTitleRenamesThroughTheLibraryAndClearsBackToAutomatic() async throws {
    #expect(ReaderTitle.change(from: "Team sync", to: "Team sync") == nil)
    #expect(ReaderTitle.change(from: "Team sync", to: "  Team sync \n") == nil)
    #expect(ReaderTitle.change(from: "Team sync", to: "Q3 budget\nreview ") == "Q3 budget review")
    #expect(ReaderTitle.change(from: "Team sync", to: "   ") == "")
    #expect(ReaderTitle.change(from: "Team sync", to: String(repeating: "a", count: 500))?.count == MeetingTitle.limit)

    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning")
    let library = MeetingLibrary(root: fixture.root)
    library.refresh()
    for _ in 0..<200 where library.selected?.id != dir { try await Task.sleep(for: .milliseconds(25)) }
    let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    let automatic = try #require(library.selected?.title)
    library.renaming = dir
    library.beginReaderRename(dir)
    #expect(library.renaming == nil && library.readerRename == dir)
    library.renaming = dir
    #expect(library.readerRename == nil && library.renaming == dir)
    library.renaming = nil
    library.beginReaderRename(dir)
    let other = try fixture.add("Garden review", 2)
    library.renaming = other
    #expect(library.readerRename == dir && library.renaming == other)
    library.endReaderRename(other)
    #expect(library.readerRename == dir)
    library.endReaderRename(dir)
    #expect(library.readerRename == nil && library.renaming == other)
    library.renaming = nil
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("user.json").path))
    library.rename(dir, to: try #require(ReaderTitle.change(from: automatic, to: " Opening night plan ")))
    #expect(library.selected?.title == "Opening night plan" && dir.lastPathComponent.hasSuffix("courtyard-cinema-planning"))
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("user.json").path))
    library.rename(dir, to: try #require(ReaderTitle.change(from: "Opening night plan", to: "")))
    #expect(library.selected?.title == automatic)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before)

    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let meeting = try #require(library.selected)
    for editing in [false, true] {
        let page = VStack(alignment: .leading) {
            ReaderTitle(library: library, meeting: meeting, editable: true, editing: editing)
        }
        .padding(40).frame(width: 720, height: 170, alignment: .topLeading)
        .background(Color.paper).foregroundStyle(Color.type).tint(Color.rust)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 170), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: page)
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await Task.sleep(for: .milliseconds(350))
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("title-\(editing ? "rename" : "idle")-\(dark ? "dark" : "light").png"))
        }
    }
}
