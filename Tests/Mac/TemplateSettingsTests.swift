import AppKit
import SwiftUI
import Testing
@testable import quill

/// Renders the Template section the way Settings shows it, light and dark,
/// with one of the person's own templates present.
@Suite struct SummarySettingsTests {
    @MainActor @Test func nativeSettingsTemplate() async throws {
        guard let destination = ProcessInfo.processInfo.environment["QUILL_SETTINGS_RENDER_DIR"] else { return }
        _ = NSApplication.shared
        let output = URL(fileURLWithPath: destination, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("# Weekly staff\n> Wins, risks and asks for the Monday meeting\n## Summary\nTwo sentences.".utf8)
            .write(to: folder.appendingPathComponent("weekly-staff.md"))
        let suite = "quilla-summary-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SummaryTemplates.setDefault("weekly-staff", defaults)

        let content = SettingsCard("Template") { SummaryTemplateSettings(folder: folder, defaults: defaults) }
            .padding(24).frame(width: 620).background(Color.paper)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 260), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(400))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: output.appendingPathComponent("summary-template-\(name).png"))
            #expect(png.count > 2_000)
        }
    }
}
