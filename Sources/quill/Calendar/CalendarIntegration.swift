import EventKit
import SwiftUI

@MainActor
final class CalendarIntegration: NSObject {
    private let suggestions = CalendarSuggestions(source: EventKitSource(), authorized: { EventKitSource.authorized })
    private var preferred: CalendarMeeting.ID?
    private var choice: CalendarChoice?
    private var customName: Binding<String>?
    private var pending: MeetingContext?
    private var refreshTask: Task<Void, Never>?
    private var observing = false
    private let idle: () -> Bool
    private let saved: (String) -> Void

    private init(idle: @escaping () -> Bool, saved: @escaping (String) -> Void) {
        self.idle = idle
        self.saved = saved
    }

    static func install(menuBar: MenuBarController, idle: @escaping () -> Bool, saved: @escaping (String) -> Void) {
        let integration = CalendarIntegration(idle: idle, saved: saved)
        Summarizer.context = { CalendarSummary.context(in: $0) }
        SettingsSections.add("calendar", to: .recording, title: "Calendar") {
            CalendarSettingsView(suggestions: integration.suggestions, toggle: { integration.toggle($0) })
        }
        RecordingHooks.confirmed = { integration.confirm() }
        RecordingHooks.started = { dir, confirmed in integration.started(in: dir, confirmed: confirmed) }
        menuBar.extraItems = { integration.menuItems() }
        if integration.suggestions.enabled { integration.observe() }
    }

    private func toggle(_ enabled: Bool) {
        if enabled {
            Task {
                await suggestions.enable()
                if suggestions.enabled { observe(alreadyLoaded: true) }
            }
        } else {
            suggestions.disable()
            RecordingStart.accessory = nil
            clearChoice()
            refreshTask?.cancel()
            NotificationCenter.default.removeObserver(self)
            observing = false
        }
    }

    private func observe(alreadyLoaded: Bool = false) {
        guard !observing else { return }
        observing = true
        RecordingStart.accessory = { self.accessory(name: $0) }
        for name in [Notification.Name.EKEventStoreChanged, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
        refresh(delay: alreadyLoaded ? .seconds(300) : .zero)
    }

    @objc nonisolated private func changed(_ notification: Notification) {
        Task { @MainActor in refresh(delay: .milliseconds(400)) }
    }

    private func refresh(delay: Duration = .zero) {
        guard suggestions.enabled else { return }
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                await suggestions.refresh()
                guard !Task.isCancelled, suggestions.allowed else { return }
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func menuItems() -> [NSMenuItem] {
        guard suggestions.enabled, idle(), let next = suggestions.agenda.next(at: Date()),
              !NSApp.windows.contains(where: { $0.identifier == RecordingStart.identifier && $0.isVisible })
        else { return [] }
        let title = next.label.count > 60 ? String(next.label.prefix(59)) + "…" : next.label
        let item = NSMenuItem(title: "Record · \(title)", action: #selector(offer(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = next.id
        item.toolTip = next.label
        return [item]
    }

    @objc private func offer(_ item: NSMenuItem) {
        guard idle(), suggestions.allowed else { return }
        preferred = item.representedObject as? CalendarMeeting.ID
        defer { preferred = nil }
        RecordingHooks.offerStart()
    }

    private func accessory(name: Binding<String>) -> AnyView {
        clearChoice()
        let choice = CalendarChoice(agenda: suggestions.agenda, now: Date(), preferred: preferred)
        guard !choice.meetings.isEmpty else { return AnyView(EmptyView()) }
        self.choice = choice
        customName = name
        return AnyView(CalendarChoiceView(choice: choice, name: name, suggestions: suggestions).onDisappear {
            if self.choice === choice { self.clearChoice() }
        })
    }

    private func confirm() {
        pending = choice?.confirmed(in: suggestions.agenda, now: Date(), customName: customName?.wrappedValue ?? "")
        pending?.summaryConsent = suggestions.summaryConsent
        choice = nil
        customName = nil
    }

    private func clearChoice() {
        choice = nil
        customName = nil
        pending = nil
    }

    private func started(in dir: URL, confirmed: Bool) {
        defer { clearChoice() }
        guard confirmed, suggestions.allowed, let pending else { return }
        Task {
            let success = await Task.detached(priority: .utility) {
                (try? pending.create(in: dir)) != nil
            }.value
            if success {
                saved(dir.lastPathComponent)
            } else {
                notifyUser(title: "Calendar details couldn’t be saved", body: "Your recording is unaffected.")
            }
        }
    }
}
