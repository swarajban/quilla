import AppKit
import SwiftUI
import Testing
@testable import quill

@MainActor @Test func recordingPillShowsTimeLevelsAndStopWithoutTakingFocus() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    _ = NSApplication.shared
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    var panels: [NSWindow] { NSApp.windows.filter { $0.identifier == RecordingPill.identifier && $0.isVisible } }
    let signals = LiveSignals()
    (signals.elapsed, signals.microphone, signals.system) = ("12:34", 0.62, 0.28)
    let pill = RecordingPill()
    var stops = 0
    pill.show(signals: signals, stop: { stops += 1 }, open: {})
    pill.show(stop: { stops += 100 }, open: {})
    #expect(pill.isShown && panels.count == 1)
    let panel = try #require(panels.first as? NSPanel)
    #expect(panel.styleMask.contains(.nonactivatingPanel) && panel.level == .floating && !panel.canBecomeMain)
    #expect(panel.sharingType == .none && panel.isMovableByWindowBackground && !panel.hidesOnDeactivate)
    #expect(panel.frame.height == 32 && panel.frame.width > 120 && panel.frame.width < 260)
    let host = try #require(panel.contentView)
    func render(_ name: String, dark: Bool) async throws {
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }
    try await render("recording-pill-light", dark: false)
    try await render("recording-pill-dark", dark: true)
    let originalSize = panel.frame.size
    signals.elapsed = "1:23:45"
    signals.stopsIn = 45
    try await render("recording-pill-stopping-dark", dark: true)
    #expect(panel.frame.size == originalSize)
    pill.close()
    pill.close()
    #expect(!pill.isShown && panels.isEmpty && stops == 0)

    let bar = MenuBarController()
    let menu = try #require(bar.toggleItem.menu)
    var enabled = false
    bar.pillEnabled = { enabled }
    bar.onTogglePill = { enabled.toggle() }
    bar.menuNeedsUpdate(menu)
    let item = try #require(menu.items.first { $0.title == "Show Recording Pill" })
    #expect(item.state == .off)
    menu.performActionForItem(at: menu.index(of: item))
    #expect(enabled && item.state == .on)
}
