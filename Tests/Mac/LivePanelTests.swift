import AppKit
import Testing
@testable import quill

@MainActor @Test func floatingTranscriptAppendsAndStaysWhereItWasScrolled() async throws {
    guard ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] != nil else { return }
    _ = NSApplication.shared
    let panel = LiveTranscriptPanel()
    panel.setContentSize(NSSize(width: 420, height: 520))
    panel.orderFront(nil)
    defer { panel.close() }
    let scroll = try #require(panel.contentView as? NSScrollView)
    let view = try #require(scroll.documentView as? NSTextView)
    var segments = (0..<200).map {
        (speaker: $0.isMultiple(of: 2) ? "me" : "them", start: Double($0),
         text: "Line \($0) about the courtyard seating plan and the rain cover.")
    }
    panel.render(segments)
    #expect(view.frame.height > 2000 && scroll.documentVisibleRect.maxY >= view.frame.height - 30)
    try await Task.sleep(for: .milliseconds(200))
    let first = panel.shown
    #expect(first.hasPrefix("me: Line 0 about") && first.hasSuffix("Line 199 about the courtyard seating plan and the rain cover."))
    #expect(view.frame.height > 2000 && scroll.documentVisibleRect.maxY >= view.frame.height - 30)
    let originalHeight = view.frame.height
    panel.setContentSize(NSSize(width: 230, height: 520))
    scroll.layoutSubtreeIfNeeded()
    #expect(view.frame.height > originalHeight)
    #expect(scroll.documentVisibleRect.maxY >= view.frame.height - 30)

    scroll.contentView.scroll(to: .zero)
    scroll.reflectScrolledClipView(scroll.contentView)
    #expect(scroll.documentVisibleRect.maxY >= view.frame.height - 30)

    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
    scroll.contentView.scroll(to: .zero)
    scroll.reflectScrolledClipView(scroll.contentView)
    #expect(scroll.documentVisibleRect.minY < 5)

    view.setSelectedRange(NSRange(location: 10, length: 20))
    scroll.contentView.scroll(to: .zero)
    scroll.reflectScrolledClipView(scroll.contentView)
    panel.setContentSize(NSSize(width: 420, height: 520))
    #expect(scroll.documentVisibleRect.minY < 5)
    segments[199].text += " And one more thing."
    segments.append((speaker: "them", start: 200, text: "A new turn."))
    panel.render(segments)
    try await Task.sleep(for: .milliseconds(200))
    #expect(panel.shown.hasPrefix(first) && panel.shown.hasSuffix(" And one more thing.\n\nthem: A new turn."))
    #expect(view.selectedRange() == NSRange(location: 10, length: 20))
    #expect(scroll.documentVisibleRect.minY < 5)

    let length = view.textStorage?.length
    panel.render(segments)
    #expect(view.textStorage?.length == length && view.selectedRange() == NSRange(location: 10, length: 20))

    segments.insert((speaker: "them", start: 198.5, text: "A late turn."), at: 199)
    panel.render(segments)
    #expect(panel.shown.contains("them: A late turn."))
    #expect(view.selectedRange() == NSRange(location: 10, length: 20))
    #expect(scroll.documentVisibleRect.minY < 5)

    view.scrollToEndOfDocument(nil)
    try await Task.sleep(for: .milliseconds(200))
    segments.append((speaker: "me", start: 201, text: "Following again."))
    panel.render(segments)
    try await Task.sleep(for: .milliseconds(200))
    #expect(scroll.documentVisibleRect.maxY >= view.frame.height - 30)

    segments[0].text = "Changed."
    panel.render(segments)
    #expect(panel.shown.hasPrefix("me: Changed.\n\nthem: Line 1 "))
}
