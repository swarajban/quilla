import SwiftUI

/// The meeting being recorded: the notepad beside the live transcript.
struct LiveMeetingView: View {
    let library: MeetingLibrary
    let live: MeetingLibrary.Live

    private let signals = LiveSignals.shared
    private var status: LiveStatus {
        LiveStatus(stream: live.stream, quiet: live.quiet, stopsIn: signals.stopsIn, recordOnly: signals.recordOnly)
    }

    var body: some View {
        content.onChange(of: library.focusFind, initial: true) { library.focusFind = false }
    }

    private var content: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.horizontal, 30).padding(.top, geometry.size.height < 620 ? 12 : 24).padding(.bottom, 16)
                Divider()
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        title("Your notes", symbol: "square.and.pencil").padding(.leading, 30)
                        NotesPane(dir: live.meeting.id, focused: true, editable: !library.readOnly)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        title(signals.recordOnly ? "Audio" : "Live transcript", symbol: "waveform").padding(.leading, 22)
                        state.padding(.horizontal, 22).padding(.bottom, 10)
                        LiveTranscript(segments: live.segments, status: status)
                    }
                    .frame(width: max(250, min(400, geometry.size.width * 0.4)))
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("RECORDING").tracking(1.4)
                    Text(live.elapsed).monospacedDigit()
                }
                .accessibilityElement(children: .ignore).accessibilityLabel("Recording, \(live.elapsed) elapsed")
                Spacer()
                AskButton().buttonStyle(.bordered).controlSize(.small)
                Button("Stop", systemImage: "stop.fill") { library.record() }
                    .buttonStyle(.bordered).controlSize(.small).pointingHand().help("Stop recording (⌘R)")
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.rust)
            Text(live.meeting.title)
                .font(.system(size: 30, weight: .semibold, design: .serif))
                .lineLimit(1).minimumScaleFactor(0.7).textSelection(.enabled)
            HStack(spacing: 17) {
                Text("Started \(live.meeting.time)")
                LiveLevels()
                if live.meeting.meet { Label("Google Meet", systemImage: "video") }
            }.font(.system(size: 13)).foregroundStyle(Color.muted).lineLimit(1)
        }
    }

    private func title(_ name: String, symbol: String) -> some View {
        Label(name, systemImage: symbol)
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.rust).frame(height: 40)
    }

    private var state: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle().fill(status.tone == .attention ? Color.rust : status.tone == .steady ? Color.sage : Color.muted)
                .frame(width: 7, height: 7).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(status.text).fontWeight(.medium)
                    .foregroundStyle(status.tone == .attention ? Color.rust : Color.type)
                if let detail = status.detail {
                    Text(detail).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
                }
                if signals.stopsIn != nil {
                    Button("Keep Recording") { signals.keepRecording() }
                        .buttonStyle(.bordered).controlSize(.small).pointingHand().padding(.top, 3)
                        .help("Carry on through the silence; this recording will not stop by itself")
                }
            }
        }
        .font(.system(size: 12))
    }
}

/// A small meter for each recorded track, so it is plain that both the
/// microphone and the Mac's own audio are arriving.
private struct LiveLevels: View {
    private let signals = LiveSignals.shared

    var body: some View {
        HStack(spacing: 14) {
            meter("Mic", symbol: "mic", level: signals.microphone)
            meter("Mac audio", symbol: "speaker.wave.2", level: signals.system)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone \(signals.microphone > 0.05 ? "has sound" : "is quiet"). Mac audio \(signals.system > 0.05 ? "has sound" : "is quiet").")
    }

    private func meter(_ name: String, symbol: String, level: Float) -> some View {
        HStack(spacing: 6) {
            Label(name, systemImage: symbol)
            Capsule().fill(Color.muted.opacity(0.22)).frame(width: 46, height: 5)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.sage)
                        .frame(width: level > 0 ? max(5, 46 * CGFloat(min(1, level))) : 0, height: 5)
                }
        }
    }
}

/// Live turns that stay on the newest words until the reader scrolls away,
/// then wait with a way back.
private struct LiveTranscript: View {
    let segments: [Transcript.Segment]
    let status: LiveStatus
    var body: some View {
        if segments.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "waveform").font(.title2)
                Text(status.tone == .steady && status.detail == nil ? "Waiting for speech" : status.text)
                    .font(.system(size: 17, weight: .medium, design: .serif))
            }
            .foregroundStyle(Color.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TranscriptDocument(segments: segments)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct TranscriptDocument: NSViewRepresentable {
    let segments: [Transcript.Segment]

    func makeNSView(context: Context) -> LiveTurns { LiveTurns(frame: NSRect(x: 0, y: 0, width: 320, height: 300)) }
    func updateNSView(_ view: LiveTurns, context: Context) { view.render(segments) }
}

@MainActor
final class LiveTurns: NSView {
    private final class JumpButton: NSButton {
        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, !isHidden, let action else { return false }
            return sendAction(action, to: target)
        }
    }

    let scroll = NSScrollView()
    let text = NSTextView()
    let jump: NSButton = JumpButton(title: "Jump to latest", target: nil, action: nil)
    private var shown = [Transcript.Segment]()
    private var starts = [Int]()

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.frame = bounds
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        text.frame = scroll.bounds
        text.isEditable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 17, height: 6)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.minSize = .zero
        text.setAccessibilityLabel("Live transcript")
        _ = text.layoutManager
        scroll.documentView = text
        addSubview(scroll)
        jump.target = self
        jump.action = #selector(latest)
        jump.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        jump.imagePosition = .imageLeading
        jump.setAccessibilityLabel("Jump to latest")
        jump.bezelStyle = .rounded
        jump.bezelColor = NSColor(Color.clay)
        jump.sizeToFit()
        jump.isHidden = true
        addSubview(jump)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
    }

    required init?(coder: NSCoder) { nil }

    private var atEnd: Bool { text.bounds.maxY - scroll.documentVisibleRect.maxY <= 24 }

    @objc private func moved() { jump.isHidden = atEnd }

    @objc private func latest() {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, text.bounds.height - scroll.contentView.bounds.height)))
        scroll.reflectScrolledClipView(scroll.contentView)
        moved()
    }

    override func layout() {
        super.layout()
        jump.setFrameOrigin(NSPoint(x: (bounds.width - jump.frame.width) / 2, y: 12))
        guard scroll.frame != bounds else { return }
        let follow = shown.isEmpty || atEnd
        scroll.frame = bounds
        fit(follow: follow)
    }

    private func fit(follow: Bool) {
        text.setFrameSize(NSSize(width: scroll.contentSize.width, height: text.bounds.height))
        if let container = text.textContainer, let layout = text.layoutManager {
            layout.ensureLayout(for: container)
            let height = ceil(layout.usedRect(for: container).maxY) + 2 * text.textContainerInset.height
            text.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, height)))
        }
        if follow { latest() } else { moved() }
    }

    func render(_ segments: [Transcript.Segment]) {
        guard let storage = text.textStorage, segments != shown else { return }
        let follow = shown.isEmpty || atEnd
        var common = 0
        while common < min(segments.count, shown.count), segments[common] == shown[common] { common += 1 }
        let selection = text.selectedRange()
        let offset = scroll.contentView.bounds.origin
        storage.beginEditing()
        if common < starts.count {
            storage.deleteCharacters(in: NSRange(location: starts[common], length: storage.length - starts[common]))
            starts.removeSubrange(common...)
        }
        let unchanged = storage.length
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        style.paragraphSpacing = 14
        for turn in segments.dropFirst(common) {
            starts.append(storage.length)
            storage.append(NSAttributedString(string: turn.displayName, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor(turn.speaker == "me" ? Color.rust : Color.sage)
            ]))
            storage.append(NSAttributedString(string: "  \(Transcript.clock(turn.start_ms))\n", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor(Color.muted)
            ]))
            storage.append(NSAttributedString(string: turn.text + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor(Color.type), .paragraphStyle: style
            ]))
        }
        storage.endEditing()
        shown = segments
        if selection.length > 0, NSMaxRange(selection) <= unchanged { text.setSelectedRange(selection) }
        fit(follow: follow)
        if !follow {
            scroll.contentView.scroll(to: offset)
            scroll.reflectScrolledClipView(scroll.contentView)
            moved()
        }
    }
}
