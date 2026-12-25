import SwiftUI
import Testing
@testable import quill

private struct PreviewCalendar: CalendarSource {
    let meeting: CalendarMeeting
    func requestAccess() async -> Bool { false }
    func meetings(from start: Date, to end: Date) async -> [CalendarMeeting] { [meeting] }
}

@MainActor @Test func calendarControlsInBothAppearances() async throws {
    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let now = Date()
    let meeting = try #require(CalendarMeeting(item: "demo", start: now, end: now.addingTimeInterval(900),
        title: "Courtyard planning", participants: ["Guest"], callDetails: ["https://zoom.us/j/1234"]))
    let model = CalendarSuggestions(defaults: defaults, source: PreviewCalendar(meeting: meeting), authorized: { true })
    await model.enable()
    let choice = CalendarChoice(agenda: model.agenda, now: now)
    let prompt = RecordingPrompt(options: RecordingPrompt.Options(), names: ["Studio sync"], inputs: [],
                                 canSeparate: true, processing: "Audio goes to xAI for transcription.",
                                 accessory: AnyView(CalendarChoiceView(choice: choice, name: .constant(""),
                                                                      suggestions: model)))
    let content = HStack(alignment: .center, spacing: 0) {
        SettingsCard("Calendar") {
            CalendarSettingsView(suggestions: model, toggle: { _ in }).toggleStyle(.switch)
        }.padding(24).frame(width: 480)
        Divider()
        prompt
    }.fixedSize().foregroundStyle(Color.type).tint(Color.rust).background(Color.paper)
    _ = NSApplication.shared
    let view = NSHostingView(rootView: content)
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
    panel.contentView = view
    panel.setContentSize(view.fittingSize)
    panel.orderFront(nil)
    defer { panel.orderOut(nil) }
    for dark in [false, true] {
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(300))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: output.appendingPathComponent(dark ? "calendar-dark.png" : "calendar-light.png"))
    }
}
