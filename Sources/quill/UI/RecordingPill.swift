import SwiftUI

/// An optional small always-on-top indicator of the recording in progress:
/// elapsed time, both input levels and Stop. Off unless chosen in the status
/// menu. It never takes focus and can be dragged anywhere; it remembers where.
@MainActor
final class RecordingPill {
    static let identifier = NSUserInterfaceItemIdentifier("quilla.recordingPill")
    private static let key = "showsRecordingPill"
    private var panel: NSPanel?

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    private final class Host<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    var isShown: Bool { panel != nil }

    func show(signals: LiveSignals = .shared, stop: @escaping () -> Void, open: @escaping () -> Void) {
        guard panel == nil else { return }
        let host = Host(rootView: RecordingPillView(signals: signals, stop: stop, open: open))
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.identifier = Self.identifier
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.sharingType = .none
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.midX - panel.frame.width / 2, y: screen.maxY - 10))
        }
        // A place the user dragged it to wins over the default.
        panel.setFrameAutosaveName("Quilla.recordingPill")
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        panel.orderOut(nil)
        RunLoop.main.perform { withExtendedLifetime(panel) {} }
    }
}

struct RecordingPillView: View {
    let signals: LiveSignals
    var stop: () -> Void = {}
    var open: () -> Void = {}

    var body: some View {
        HStack(spacing: 9) {
            Circle().fill(.red).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(signals.elapsed).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .foregroundStyle(Color.type).frame(width: 62)
            Group {
                if let stopsIn = signals.stopsIn {
                    Button("Keep \(RecorderStatus.clock(stopsIn))") { signals.keepRecording() }
                        .buttonStyle(.bordered).controlSize(.mini).pointingHand()
                        .accessibilityLabel("Keep recording. Stopping in \(stopsIn) seconds")
                        .help("Stopping in \(RecorderStatus.clock(stopsIn)) because of silence. Keep recording.")
                } else {
                    VStack(spacing: 3) {
                        level(signals.microphone)
                        level(signals.system)
                    }
                    .accessibilityHidden(true)
                }
            }
            .frame(width: 76)
            Button(action: open) { Image(systemName: "macwindow") }
                .buttonStyle(.plain).foregroundStyle(Color.muted).pointingHand()
                .help("Show the recording in Quilla").accessibilityLabel("Show the recording in Quilla")
            Button(action: stop) { Image(systemName: "stop.fill") }
                .buttonStyle(.plain).foregroundStyle(Color.rust).pointingHand()
                .help("Stop recording").accessibilityLabel("Stop recording")
        }
        .padding(.horizontal, 13).frame(height: 32)
        .background(Color.paper, in: Capsule())
        .overlay(Capsule().stroke(Color.muted.opacity(0.25)))
        .tint(Color.rust)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording, \(signals.elapsed) elapsed")
    }

    private func level(_ value: Float) -> some View {
        Capsule().fill(Color.muted.opacity(0.22)).frame(width: 66, height: 4)
            .overlay(alignment: .leading) {
                Capsule().fill(Color.sage).frame(width: value > 0 ? max(4, 66 * CGFloat(min(1, value))) : 0, height: 4)
            }
    }
}
