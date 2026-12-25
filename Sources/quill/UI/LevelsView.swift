import AppKit

/// Two small meters in the status menu, one per recorded track, so it is
/// plain at a glance that both the microphone and the Mac's audio arrive.
final class LevelsView: NSView {
    private var microphone: Float = 0
    private var system: Float = 0

    func show(microphone: Float, system: Float) {
        guard microphone != self.microphone || system != self.system else { return }
        self.microphone = microphone
        self.system = system
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        for (row, entry) in [("Microphone", microphone), ("Mac audio", system)].enumerated() {
            let top = 6 + CGFloat(row) * 20
            (entry.0 as NSString).draw(at: NSPoint(x: 22, y: top), withAttributes: attributes)
            let track = NSRect(x: 104, y: top + 5, width: max(40, bounds.width - 104 - 22), height: 6)
            NSColor.tertiaryLabelColor.withAlphaComponent(0.25).setFill()
            NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
            guard entry.1 > 0 else { continue }
            var filled = track
            filled.size.width = max(6, track.width * CGFloat(min(1, entry.1)))
            (entry.1 > 0.96 ? NSColor.systemRed : NSColor.systemGreen).setFill()
            NSBezierPath(roundedRect: filled, xRadius: 3, yRadius: 3).fill()
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .levelIndicator }
    override func accessibilityLabel() -> String? {
        "Input levels. Microphone \(microphone > 0.05 ? "has sound" : "is quiet"). Mac audio \(system > 0.05 ? "has sound" : "is quiet")."
    }
}
