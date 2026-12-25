import Foundation
import Observation

@Observable @MainActor
final class CalendarChoice {
    let meetings: [CalendarMeeting]
    var selection: CalendarMeeting.ID?

    init(agenda: CalendarAgenda, now: Date, preferred: CalendarMeeting.ID? = nil) {
        var options = agenda.choices(at: now)
        if let preferred, let event = agenda.meetings.first(where: { $0.id == preferred && $0.end > now }) {
            options.removeAll { $0.id == preferred }
            options.insert(event, at: 0)
            selection = preferred
        } else if preferred == nil && options.count == 1 && options[0].hasCall {
            selection = options[0].id
        }
        meetings = options
    }

    var selected: CalendarMeeting? {
        meetings.first { $0.id == selection }
    }

    func confirmed(in agenda: CalendarAgenda, now: Date, customName: String) -> MeetingContext? {
        guard customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let selected, selected.end > now, agenda.meetings.contains(selected) else { return nil }
        return selected.context
    }
}
