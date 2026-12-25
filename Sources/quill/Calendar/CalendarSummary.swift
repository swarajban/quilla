import Foundation

enum CalendarSummary {
    static func context(in dir: URL, defaults: UserDefaults = .standard,
                        authorized: () -> Bool = { EventKitSource.authorized },
                        current: () -> SummaryDestination = Config.summaryDestination) -> SummaryContext? {
        guard !EngineAccess.browseOnly, let consent = CalendarSuggestions.currentConsent(defaults), authorized(),
              let local = MeetingContext.read(in: dir), local.summaryConsent == consent,
              MeetingPolicy.decide(.text, for: dir, provider: current().rawValue) == .allowed(pinned: true)
        else { return nil }
        return SummaryContext(title: local.title, participants: local.participants)
    }
}
