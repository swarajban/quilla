import Foundation

struct CalendarMeeting: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let item: String
        let start: Date
    }

    let id: ID
    let end: Date
    let context: MeetingContext
    let hasCall: Bool

    var start: Date { id.start }

    init?(item: String, start: Date, end: Date, title: String?, participants: [String],
          allDay: Bool = false, cancelled: Bool = false, declined: Bool = false,
          callDetails: [String] = []) {
        guard !allDay, !cancelled, !declined, end > start else { return nil }
        let context = MeetingContext(title: title, participants: participants)
        guard context.title != nil else { return nil }
        self.id = ID(item: item, start: start)
        self.end = end
        self.context = context
        self.hasCall = callDetails.contains {
            Self.callLink.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
        }
    }

    private static let callLink = try! NSRegularExpression(pattern: #"""
    (?ix) https:// (?:
        meet\.google\.com/(?:[a-z]{3}-[a-z]{4}-[a-z]{3}|lookup/[\w-]+)
      | (?:[a-z0-9-]+\.)*zoom\.(?:us|com)/(?:j|s|my|w)/[\w.-]+
      | teams\.(?:microsoft\.com|live\.com|cloud\.microsoft)/(?:l/meetup-join|meet)/[^\s<>]+
    )
    """#)
}

protocol CalendarSource: Sendable {
    func requestAccess() async -> Bool
    func meetings(from start: Date, to end: Date) async -> [CalendarMeeting]
}

struct CalendarAgenda: Sendable {
    private(set) var meetings: [CalendarMeeting] = []

    static func load(from source: any CalendarSource, now: Date) async -> Self {
        let horizon = now.addingTimeInterval(24 * 3600)
        let results = await source.meetings(from: now, to: horizon)
        var seen = Set<CalendarMeeting.ID>()
        return Self(meetings: results.filter {
            $0.start < horizon && $0.end > now && seen.insert($0.id).inserted
        }.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.hasCall != $1.hasCall { return $0.hasCall }
            return $0.id.item < $1.id.item
        })
    }

    func choices(at now: Date) -> [CalendarMeeting] {
        let cutoff = now.addingTimeInterval(5 * 60)
        return meetings.filter { $0.end > now && $0.start <= cutoff }.sorted {
            if $0.hasCall != $1.hasCall { return $0.hasCall }
            let lhs = abs($0.start.timeIntervalSince(now))
            let rhs = abs($1.start.timeIntervalSince(now))
            return lhs < rhs
        }
    }

    func next(at now: Date) -> CalendarMeeting? {
        meetings.first { $0.start >= now } ?? choices(at: now).first
    }
}
