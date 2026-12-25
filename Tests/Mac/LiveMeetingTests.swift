import AppKit
import SwiftUI
import Testing
@testable import quill

private extension NSView {
    func all<T: NSView>(_ type: T.Type) -> [T] {
        subviews.flatMap { view in [view as? T].compactMap { $0 } + view.all(type) }
    }
}

@MainActor private func eventually(_ what: String, _ ready: () -> Bool) async throws {
    for _ in 0..<200 {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out waiting for \(what)")
    try #require(ready())
}

/// Activate a control by its accessibility name, as VoiceOver would.
@MainActor private func press(_ name: String, in root: NSView) -> Bool {
    var queue: [Any] = [root]
    var visited = 0
    while !queue.isEmpty, visited < 20_000 {
        visited += 1
        guard let element = queue.removeFirst() as? NSAccessibilityProtocol else { continue }
        if element.accessibilityLabel() == name || element.accessibilityTitle() == name,
           element.accessibilityPerformPress() { return true }
        queue += element.accessibilityChildren() ?? []
    }
    return false
}

@MainActor private func remaining(_ scroll: NSScrollView) -> CGFloat {
    guard let document = scroll.documentView else { return 0 }
    return document.isFlipped ? document.frame.height - scroll.documentVisibleRect.maxY : scroll.documentVisibleRect.minY
}

@MainActor private func scroll(_ view: NSScrollView, toLatest latest: Bool) {
    guard let document = view.documentView else { return }
    let far = max(0, document.frame.height - view.contentView.bounds.height)
    view.contentView.scroll(to: NSPoint(x: 0, y: latest == document.isFlipped ? far : 0))
    view.reflectScrolledClipView(view.contentView)
}

@MainActor @Test func liveNotepadBesideTheTranscript() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    NSApplication.shared.setActivationPolicy(.regular)
    let library = MeetingLibrary(root: fixture.root)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 800),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: LibraryView(library: library))
    host.sizingOptions = []
    window.contentView = host
    window.orderFront(nil)
    defer { window.close() }
    func render(_ name: String, dark: Bool) async throws {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(450))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }

    _ = try fixture.add("Wayfinding and signage", 3, 22)
    let dir = try fixture.add("Courtyard production call", -1, meet: true)
    library.refresh()
    try await eventually("the library") { !library.loading }
    library.started(LocalMeeting(id: dir, started: fixture.now, duration: 0, meet: true), stream: "off")
    try await eventually("the notepad") { !host.all(NotesTextView.self).isEmpty }
    try await render("live-empty-light", dark: false)

    let store = NotesStore.store(for: dir)
    store.origin = Date().addingTimeInterval(-754)
    var editor = try #require(host.all(NotesTextView.self).first)
    #expect(editor.isEditable && editor.string.isEmpty)
    func type(_ text: String) { editor.insertText(text, replacementRange: editor.selectedRange()) }
    func pressReturn() { editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
    type("# Courtyard pilot")
    pressReturn()
    type("- Three nights in June, 80 seats")
    pressReturn()
    type("Ask Lee about the rain plan")
    pressReturn()
    #expect(editor.string == "# Courtyard pilot\n- Three nights in June, 80 seats\n- Ask Lee about the rain plan\n- ")
    pressReturn()
    #expect(editor.string == "# Courtyard pilot\n- Three nights in June, 80 seats\n- Ask Lee about the rain plan\n")
    #expect(store.notes.text == editor.string)
    #expect(store.notes.lines.map { $0.at.map { (754...760).contains($0) } } == [true, true, true, nil])
    #expect(editor.stamps == store.notes.lines.map(\.at))
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.md").path))
    try await eventually("the autosave") { MeetingNotes.read(in: dir)?.text == store.notes.text }
    #expect(try String(contentsOf: dir.appendingPathComponent("notes.md"), encoding: .utf8).hasPrefix("# Courtyard pilot <!-- 12:3"))

    library.live?.elapsed = "12:41"
    library.live?.stream = "live"
    library.live?.segments = turns
    (LiveSignals.shared.microphone, LiveSignals.shared.system) = (0.62, 0.28)
    try await render("live-light", dark: false)
    try await render("live-dark", dark: true)
    library.live?.quiet = true
    LiveSignals.shared.stopsIn = 45
    try await render("live-stopping-light", dark: false)
    try await render("live-stopping-dark", dark: true)
    var kept = 0
    LiveSignals.shared.keepRecording = { kept += 1 }
    LiveSignals.shared.keepRecording()
    #expect(kept == 1)
    library.live?.quiet = false
    LiveSignals.shared.reset()
    #expect(LiveSignals.shared.stopsIn == nil && LiveSignals.shared.microphone == 0)

    library.live?.segments = Array(repeating: turns, count: 40).flatMap { $0 }
    let view = try #require(host.all(LiveTurns.self).first)
    let transcript = view.scroll
    try await eventually("the newest words") { remaining(transcript) < 2 && (transcript.documentView?.frame.height ?? 0) > 2000 }
    scroll(transcript, toLatest: false)
    view.text.setSelectedRange(NSRange(location: 0, length: 3))
    try await Task.sleep(for: .milliseconds(600))
    library.live?.segments += turns
    library.live?.stream = "reconnecting…"
    try await Task.sleep(for: .milliseconds(500))
    #expect(remaining(transcript) > 1000)
    #expect(view.text.selectedRange() == NSRange(location: 0, length: 3))
    #expect(!view.jump.isHidden)
    try await render("live-reading-back-dark", dark: true)
    #expect(press("Jump to latest", in: view.jump))
    try await eventually("the jump to the newest words") { remaining(transcript) < 2 }
    let before = view.text.string.utf16.count
    library.live?.segments += turns
    try await eventually("following again") { view.text.string.utf16.count > before && remaining(transcript) < 2 }
    scroll(transcript, toLatest: false)
    try await Task.sleep(for: .milliseconds(600))
    #expect(remaining(transcript) > 1000)
    scroll(transcript, toLatest: true)
    try await eventually("the end of the transcript") { remaining(transcript) < 2 && view.jump.isHidden }
    try await Task.sleep(for: .milliseconds(600))
    library.live?.segments += turns
    try await Task.sleep(for: .milliseconds(600))
    try await eventually("following after scrolling back down") { remaining(transcript) < 2 }

    store.origin = nil
    library.stopped(processing: false)
    try await eventually("the finished meeting") { library.selected?.id == dir && library.document != nil && host.all(NotesTextView.self).isEmpty }
    #expect(!library.showNotes)
    library.showNotes = true
    try await eventually("the saved notes") { host.all(NotesTextView.self).first?.string.hasPrefix("# Courtyard pilot\n") == true }
    editor = try #require(host.all(NotesTextView.self).first)
    editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
    type("Added after the meeting")
    #expect(editor.stamps.last == .some(nil) && editor.stamps.dropLast().allSatisfy { $0 != nil })
    try await render("notes-light", dark: false)
    try await render("notes-dark", dark: true)
    library.readOnly = true
    try await eventually("read-only notes") { !editor.isEditable && editor.isSelectable }
    library.readOnly = false
    library.select(library.results.last?.id)
    #expect(!library.showNotes)
    try await eventually("leaving the notes") { host.all(NotesTextView.self).isEmpty }
    let saved = try String(contentsOf: dir.appendingPathComponent("notes.md"), encoding: .utf8)
    #expect(saved.hasSuffix(" -->\nAdded after the meeting\n") && saved.components(separatedBy: "<!--").count == 4)
}
