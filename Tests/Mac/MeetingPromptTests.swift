import AppKit
import SwiftUI
import Testing
@testable import quill

@MainActor @Test func meetingPromptOffersWithoutTakingFocus() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    _ = NSApplication.shared
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    var panels: [NSWindow] { NSApp.windows.filter { $0.identifier == MeetingPrompt.identifier && $0.isVisible } }
    let prompt = MeetingPrompt()
    #expect(!prompt.isShown && panels.isEmpty)
    prompt.show(app: "Zoom", record: {}, notNow: {}, never: {})
    prompt.show(app: "Zoom", record: {}, notNow: {}, never: {})
    #expect(prompt.isShown && panels.count == 1)
    let panel = try #require(panels.first as? NSPanel)
    #expect(panel.styleMask.contains(.nonactivatingPanel) && panel.level == .floating && !panel.canBecomeMain)
    #expect(panel.sharingType == .none && !panel.hidesOnDeactivate)
    #expect(panel.frame.width == 300 && panel.frame.height > 60 && panel.frame.height < 140)
    let host = try #require(panel.contentView)
    #expect(host.acceptsFirstMouse(for: nil))
    for dark in [false, true] {
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("meeting-prompt-\(dark ? "dark" : "light").png"))
    }
    prompt.close()
    prompt.close()
    #expect(!prompt.isShown && panels.isEmpty)

    let bar = MenuBarController()
    let menu = try #require(bar.toggleItem.menu)
    let toggle = try #require(menu.item(withTitle: "Show Meeting Prompt"))
    #expect(toggle.isHidden)
    var enabled = false
    bar.promptEnabled = { enabled }
    bar.onTogglePrompt = { enabled.toggle() }
    bar.menuNeedsUpdate(menu)
    #expect(!toggle.isHidden && toggle.state == .off)
    menu.performActionForItem(at: menu.index(of: toggle))
    #expect(enabled && toggle.state == .on)
    var ignored = ["Zoom", "FaceTime"]
    bar.ignoredApps = { ignored }
    bar.onAskAgain = { app in ignored.removeAll { $0 == app } }
    bar.menuNeedsUpdate(menu)
    let item = try #require(menu.items.first { $0.title == "Ask Again About" })
    let submenu = try #require(item.submenu)
    #expect(!item.isHidden && submenu.items.map(\.title) == ["Zoom", "FaceTime"])
    submenu.performActionForItem(at: 0)
    bar.menuNeedsUpdate(menu)
    #expect(ignored == ["FaceTime"] && submenu.items.map(\.title) == ["FaceTime"])
    ignored = []
    bar.menuNeedsUpdate(menu)
    #expect(item.isHidden)
}
