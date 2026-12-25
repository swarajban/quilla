import AppKit

/// Floating always-on-top panel showing the meeting transcript as it streams
/// in — the live counterpart to transcript.md. The caller hands over a new
/// snapshot when more words are locked; text that is already shown stays in
/// place (so it can be selected and scrolled back through) and only the new
/// part is appended. It follows the newest words only while scrolled to the end.
@MainActor
final class LiveTranscriptPanel: NSPanel, NSWindowDelegate {
    private let textView: NSTextView
    /// Set by the owner; closing the panel unchecks the menu item.
    var onClose: (() -> Void)?

    init() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 520))
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]

        textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.font = .systemFont(ofSize: 13)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.size.height = CGFloat.greatestFiniteMagnitude
        textView.minSize = .zero
        // Classic layout: the document height is exact, so "at the end" is too.
        _ = textView.layoutManager
        scroll.documentView = textView

        super.init(
            contentRect: scroll.frame,
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        title = "Live transcript"
        isFloatingPanel = true
        level = .floating
        contentView = scroll
        delegate = self
        scroll.contentView.postsBoundsChangedNotifications = true
        textView.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(geometryChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(geometryChanged), name: NSView.frameDidChangeNotification, object: textView)
        center.addObserver(self, selector: #selector(readerScrolled), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        setFrameAutosaveName("quill.liveTranscript")
    }

    func render(_ segments: [(speaker: String, start: Double, text: String)]) {
        let out = NSMutableAttributedString()
        let speakerFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let bodyFont = NSFont.systemFont(ofSize: 13)
        for (index, segment) in segments.enumerated() {
            if index > 0 { out.append(NSAttributedString(string: "\n\n", attributes: [.font: bodyFont])) }
            out.append(NSAttributedString(
                string: "\(segment.speaker): ",
                attributes: [
                    .font: speakerFont,
                    .foregroundColor: segment.speaker == "me"
                        ? NSColor.labelColor : NSColor.secondaryLabelColor,
                ]
            ))
            out.append(NSAttributedString(
                string: segment.text,
                attributes: [.font: bodyFont, .foregroundColor: NSColor.labelColor]
            ))
        }
        guard let storage = textView.textStorage, storage.string != out.string else { return }
        following = following || storage.length == 0 || atEnd
        updating = true
        defer { updating = false }
        let selection = textView.selectedRange()
        let offset = textView.enclosingScrollView?.contentView.bounds.origin
        if out.string.utf16.starts(with: storage.string.utf16) {
            storage.append(out.attributedSubstring(from: NSRange(location: storage.length, length: out.length - storage.length)))
        } else {
            let prefix = storage.string.commonPrefix(with: out.string, options: .literal).utf16.count
            let suffix = out.attributedSubstring(from: NSRange(location: prefix, length: out.length - prefix))
            storage.replaceCharacters(in: NSRange(location: prefix, length: storage.length - prefix), with: suffix)
            if selection.length > 0, NSMaxRange(selection) <= prefix { textView.setSelectedRange(selection) }
        }
        fitDocument()
        if following {
            pinToBottom()
        } else if let offset, let scroll = textView.enclosingScrollView {
            scroll.contentView.scroll(to: offset)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// The text on screen, for checks.
    var shown: String { textView.string }

    private var following = true
    private var updating = false

    @objc private func readerScrolled() { following = false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .scrollWheel, .keyDown:
            readerScrolled()
        case .leftMouseDown:
            if let contentView, contentView.frame.contains(event.locationInWindow) { readerScrolled() }
        default: break
        }
        super.sendEvent(event)
    }

    @objc private func geometryChanged() {
        guard !updating, following else { return }
        if textView.selectedRange().length > 0 {
            following = false
            return
        }
        guard !atEnd else { return }
        updating = true
        pinToBottom()
        updating = false
    }

    private var atEnd: Bool {
        guard let scroll = textView.enclosingScrollView else { return true }
        return scroll.documentVisibleRect.maxY >= textView.bounds.maxY - 24
    }

    private func fitDocument() {
        guard let scroll = textView.enclosingScrollView, let container = textView.textContainer,
              let layout = textView.layoutManager else { return }
        scroll.layoutSubtreeIfNeeded()
        textView.setFrameSize(NSSize(width: scroll.contentSize.width, height: textView.frame.height))
        layout.ensureLayout(for: container)
        let height = ceil(layout.usedRect(for: container).maxY) + 2 * textView.textContainerInset.height
        textView.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(height, scroll.contentSize.height)))
    }

    private func pinToBottom() {
        guard let scroll = textView.enclosingScrollView else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, textView.bounds.height - scroll.contentView.bounds.height)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    // Resizing keeps the newest words in view when they were in view before.
    func windowWillStartLiveResize(_ notification: Notification) { following = atEnd }
    func windowDidResize(_ notification: Notification) {
        guard !updating else { return }
        updating = true
        defer { updating = false }
        fitDocument()
        if following { pinToBottom() }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}
