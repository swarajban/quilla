import AppKit
import SwiftUI
import Testing
@testable import quill

@MainActor @Test func renderSummaryActionsAndDraft() async throws {
    guard let path = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let output = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard film series")
    let library = MeetingLibrary(root: fixture.root, index: nil)
    library.generateSummary = { _, _, _ in Issue.record("Rendering must not generate a summary") }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 400),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    @MainActor func capture<Content: View>(_ name: String, _ content: Content) async throws {
        let view = NSHostingView(rootView: content.padding(.horizontal, 36).background(Color(nsColor: .windowBackgroundColor)))
        view.sizingOptions = []
        window.contentView = view
        window.orderFront(nil)
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await Task.sleep(for: .milliseconds(450))
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: output.appendingPathComponent("reader-summary-\(name)-\(dark ? "dark" : "light").png"))
        }
    }

    try await capture("generate", ReaderGenerate(library: library, dir: dir, revision: nil))
    SummaryFailure(message: "The connection was interrupted. Check your network and try again.", kind: "offline").write(to: dir)
    try #require(SummaryFailure.read(in: dir, revision: nil)?.retryable == true)
    try await capture("retry", ReaderGenerate(library: library, dir: dir, revision: nil))
    try await capture("draft", ReaderDraft(text: "The team chose a three-night pilot in June.\n\nAri will confirm projector availability."))
}
