import AppKit
import SwiftUI

/// Plain text view for Markdown notes. The meeting time of each stamped line
/// is shown in the left margin, so the text itself stays clean.
final class NotesTextView: NSTextView {
    static let margin: CGFloat = 58

    var stamps = [Int?]() {
        didSet { if stamps != oldValue { times.needsDisplay = true } }
    }
    var placeholder = ""
    private let times = Times()

    /// The margin is its own view: the text view redraws only the lines that
    /// change, and the times beside them must not depend on that.
    private final class Times: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let notes = superview as? NotesTextView, let layoutManager = notes.layoutManager else { return }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            let text = notes.string as NSString
            let offset = notes.textContainerOrigin.y
            var index = 0
            var line = 0
            while line < notes.stamps.count, index < text.length {
                let range = text.lineRange(for: NSRange(location: index, length: 0))
                if let seconds = notes.stamps[line] {
                    let glyph = layoutManager.glyphIndexForCharacter(at: range.location)
                    let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    let top = fragment.minY + offset
                    if top > dirtyRect.maxY { break }
                    if top + fragment.height >= dirtyRect.minY {
                        let label = MeetingNotes.clock(seconds) as NSString
                        let size = label.size(withAttributes: attributes)
                        label.draw(at: NSPoint(x: bounds.width - 8 - size.width, y: top + (fragment.height - size.height) / 2),
                                   withAttributes: attributes)
                    }
                }
                index = NSMaxRange(range)
                line += 1
            }
        }
    }

    override var textContainerOrigin: NSPoint {
        NSPoint(x: Self.margin, y: super.textContainerOrigin.y)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if times.superview !== self { addSubview(times) }
        times.frame = NSRect(x: 0, y: 0, width: Self.margin, height: newSize.height)
        times.needsDisplay = true
    }

    /// Lines may have wrapped or moved: bring the margin up to date.
    func refreshTimes() {
        times.needsDisplay = true
    }

    override func draw(_ rect: NSRect) {
        super.draw(rect)
        guard string.isEmpty, let textContainer else { return }
        let origin = textContainerOrigin
        let inset = textContainer.lineFragmentPadding
        (placeholder as NSString).draw(
            in: NSRect(x: origin.x + inset, y: origin.y, width: textContainer.size.width - inset * 2, height: 80),
            withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.placeholderTextColor])
    }
}

struct NotesEditor: NSViewRepresentable {
    let store: NotesStore
    /// The store's current text; passing it makes SwiftUI refresh the view
    /// when notes are reloaded from disk.
    let text: String
    var focused = false
    var editable = true

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var store: NotesStore
        /// The store text the view last showed, so only a reload from disk
        /// replaces what the user is typing in.
        var shown = ""

        init(store: NotesStore) {
            self.store = store
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NotesTextView else { return }
            store.edit(view.string)
            // The placeholder is drawn by the text view itself.
            if shown.isEmpty != store.notes.text.isEmpty { view.needsDisplay = true }
            shown = store.notes.text
            view.stamps = store.notes.lines.map(\.at)
            view.refreshTimes()
        }

        /// Return continues a list, or ends it on an empty item.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let selection = textView.selectedRange()
            guard selector == #selector(NSResponder.insertNewline(_:)), selection.length == 0 else { return false }
            let text = textView.string as NSString
            let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
            let typed = NSRange(location: line.location, length: selection.location - line.location)
            let rest = text.substring(with: NSRange(location: selection.location, length: NSMaxRange(line) - selection.location))
            guard rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let continuation = MeetingNotes.continuation(after: text.substring(with: typed)) else { return false }
            switch continuation {
            case .next(let marker): textView.insertText("\n" + marker, replacementRange: selection)
            case .end: textView.insertText("", replacementRange: typed)
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let view = NotesTextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.importsGraphics = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.drawsBackground = false
        view.font = .systemFont(ofSize: 15)
        view.textColor = .labelColor
        view.insertionPointColor = NSColor(Color.rust)
        view.textContainerInset = NSSize(width: (NotesTextView.margin + 18) / 2, height: 16)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.placeholder = "Write notes here in Markdown. Each line keeps the meeting time it was started."
        view.setAccessibilityLabel("Meeting notes")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        view.defaultParagraphStyle = paragraph
        view.typingAttributes = [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor,
                                 .paragraphStyle: paragraph]
        view.string = text
        context.coordinator.shown = text
        view.stamps = store.notes.lines.map(\.at)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = view
        if focused {
            RunLoop.main.perform {
                MainActor.assumeIsolated { _ = view.window?.makeFirstResponder(view) }
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NotesTextView else { return }
        context.coordinator.store = store
        if text != context.coordinator.shown {
            view.string = text
            context.coordinator.shown = text
            view.undoManager?.removeAllActions(withTarget: view)
            view.refreshTimes()
            view.needsDisplay = true
        }
        view.stamps = store.notes.lines.map(\.at)
        view.isEditable = editable && !store.unavailable
    }
}

/// The notepad for one meeting: the editor plus what the user must know when
/// the file can't be read or saved.
struct NotesPane: View {
    @State private var store: NotesStore
    private let focused: Bool
    private let editable: Bool

    /// `editable` is false when the library is open for browsing only:
    /// the notes can be read and copied, and nothing is written.
    init(dir: URL, focused: Bool = false, editable: Bool = true) {
        _store = State(initialValue: NotesStore.store(for: dir))
        self.focused = focused
        self.editable = editable
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.unavailable {
                notice("notes.md in this meeting’s folder can’t be opened as a text file, so Quilla is leaving it untouched.")
                Spacer(minLength: 0)
            } else {
                NotesEditor(store: store, text: store.notes.text, focused: focused, editable: editable)
                if store.tooLong {
                    notice("These notes are longer than Quilla saves (1 MB). What is on disk is the last version that fit; shorten them and saving resumes.")
                } else if store.saveFailed {
                    notice("Couldn’t save these notes. Check the recordings folder; Quilla tries again as you type.")
                }
            }
        }
        .onAppear { store.reload() }
        .onDisappear { store.flush() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in store.flush() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.flush() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in store.reload() }
    }

    private func notice(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .foregroundStyle(Color.rust).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.vertical, 12)
    }
}
