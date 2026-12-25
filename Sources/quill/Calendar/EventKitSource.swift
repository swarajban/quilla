import EventKit
import Foundation

actor EventKitSource: CalendarSource {
    private lazy var store = EKEventStore()

    static var authorized: Bool {
        EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    func requestAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            store.requestFullAccessToEvents { granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    func meetings(from start: Date, to end: Date) -> [CalendarMeeting] {
        guard Self.authorized else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).compactMap { event in
            let guests = event.attendees ?? []
            let declined = guests.contains { $0.isCurrentUser && $0.participantStatus == .declined }
            let names: [String] = (guests + [event.organizer].compactMap { $0 }).compactMap { guest in
                guard !guest.isCurrentUser, guest.participantStatus != .declined,
                      guest.participantType != .room, guest.participantType != .resource else { return nil }
                return guest.name
            }
            guard let start = event.startDate, let end = event.endDate else { return nil }
            return CalendarMeeting(
                item: event.calendarItemIdentifier, start: start, end: end,
                title: event.title, participants: names, allDay: event.isAllDay,
                cancelled: event.status == .canceled, declined: declined,
                callDetails: [event.url?.absoluteString, event.location, event.notes].compactMap { $0 })
        }
    }
}
