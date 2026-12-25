import Foundation
import Observation

@Observable @MainActor
final class CalendarSuggestions {
    private nonisolated static let key = "calendarSuggestions"
    private nonisolated static let consentKey = "calendarSummaryConsent"
    private let defaults: UserDefaults
    private let source: any CalendarSource
    private let authorized: () -> Bool
    private(set) var enabled: Bool
    private(set) var requesting = false
    private(set) var denied = false
    private(set) var summaryConsent: UUID?
    private var cached = CalendarAgenda()
    private var revision = 0

    init(defaults: UserDefaults = .standard, source: any CalendarSource, authorized: @escaping () -> Bool) {
        self.defaults = defaults
        self.source = source
        self.authorized = authorized
        enabled = defaults.bool(forKey: Self.key)
        summaryConsent = Self.currentConsent(defaults)
    }

    nonisolated static func currentConsent(_ defaults: UserDefaults) -> UUID? {
        guard defaults.bool(forKey: key) else { return nil }
        return defaults.string(forKey: consentKey).flatMap(UUID.init(uuidString:))
    }

    func shareWithSummaries(_ share: Bool) {
        summaryConsent = share && allowed ? UUID() : nil
        defaults.set(summaryConsent?.uuidString, forKey: Self.consentKey)
    }

    var allowed: Bool { enabled && authorized() }

    var agenda: CalendarAgenda {
        allowed ? cached : CalendarAgenda()
    }

    func disable() {
        revision += 1
        enabled = false
        defaults.set(false, forKey: Self.key)
        shareWithSummaries(false)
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
            if summaryConsent != nil { shareWithSummaries(false) }
            cached = CalendarAgenda()
            return
        }
        let result = await CalendarAgenda.load(from: source, now: now)
        guard current == revision else { return }
        denied = !authorized()
        if denied && summaryConsent != nil { shareWithSummaries(false) }
        cached = denied ? CalendarAgenda() : result
    }
}
