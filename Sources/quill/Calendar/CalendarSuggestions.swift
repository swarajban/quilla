import Foundation
import Observation

@Observable @MainActor
final class CalendarSuggestions {
    private static let key = "calendarSuggestions"
    private let defaults: UserDefaults
    private let source: any CalendarSource
    private let authorized: () -> Bool
    private(set) var enabled: Bool
    private(set) var requesting = false
    private(set) var denied = false
    private var cached = CalendarAgenda()
    private var revision = 0

    init(defaults: UserDefaults = .standard, source: any CalendarSource, authorized: @escaping () -> Bool) {
        self.defaults = defaults
        self.source = source
        self.authorized = authorized
        enabled = defaults.bool(forKey: Self.key)
    }

    var allowed: Bool { enabled && authorized() }

    var agenda: CalendarAgenda {
        allowed ? cached : CalendarAgenda()
    }

    func disable() {
        revision += 1
        enabled = false
        defaults.set(false, forKey: Self.key)
        requesting = false
        denied = false
        cached = CalendarAgenda()
    }

    func enable() async {
        guard !enabled, !requesting else { return }
        requesting = true
        let current = revision
        if !authorized() {
            _ = await source.requestAccess()
        }
        guard current == revision else { return }
        requesting = false
        enabled = true
        defaults.set(true, forKey: Self.key)
        await refresh()
    }

    func refresh(now: Date = Date()) async {
        guard enabled else { return }
        revision += 1
        let current = revision
        denied = !authorized()
        guard !denied else {
            cached = CalendarAgenda()
            return
        }
        let result = await CalendarAgenda.load(from: source, now: now)
        guard current == revision else { return }
        denied = !authorized()
        cached = denied ? CalendarAgenda() : result
    }
}
