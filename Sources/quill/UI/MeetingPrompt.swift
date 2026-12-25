import SwiftUI

/// The question the meeting detector asks: a small panel in the corner of the
/// screen that never takes focus from the call. It only offers; recording
/// starts when Record is pressed.
@MainActor
final class MeetingPrompt {
    static let identifier = NSUserInterfaceItemIdentifier("quilla.meetingPrompt")
    private var panel: NSPanel?

    /// Lets the first click land on a button although the panel is not key
    /// and the app is usually not the active one.
    private final class Host<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    var isShown: Bool { panel != nil }

    func show(app: String, record: @escaping () -> Void, notNow: @escaping () -> Void, never: @escaping () -> Void) {
        close()
        let host = Host(rootView: MeetingPromptView(app: app, record: record, notNow: notNow, never: never))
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
        // Best effort to keep the question out of a screen being shared.
        panel.sharingType = .none
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.maxY - 12))
        }
        self.panel = panel
        panel.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "\(app) is using the microphone. Quilla can record this meeting from its menu bar item.",
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        panel.orderOut(nil)
        RunLoop.main.perform { withExtendedLifetime(panel) {} }
    }
}

struct MeetingPromptView: View {
    let app: String
    var record: () -> Void = {}
    var notNow: () -> Void = {}
    var never: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Plume().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Record this meeting?").font(.system(size: 14, weight: .semibold))
                    Text("\(app) is using the microphone.").font(.system(size: 12)).foregroundStyle(Color.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button("Record", action: record).buttonStyle(.borderedProminent).pointingHand()
                    Button("Not Now", action: notNow).pointingHand()
                    Menu {
                        Button("Never Ask About \(app)", action: never)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().pointingHand()
                    .accessibilityLabel("More choices")
                }
                .controlSize(.small)
            }
        }
        .padding(14).frame(width: 300, alignment: .leading)
        .background(Color.paper, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.muted.opacity(0.25)))
        .foregroundStyle(Color.type).tint(Color.rust)
    }
}
