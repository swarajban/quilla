import Foundation

/// One titled run of meetings in the sidebar: Pinned, Today, Yesterday,
/// Previous 7 Days, Previous 30 Days, then a section per month.
struct LibrarySection: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    var meetings: [LocalMeeting]
    /// Whether rows need their date as well as their time to be told apart.
    var dated: Bool { id != "today" && id != "yesterday" }

    /// Group meetings that are already newest first. Pinned meetings appear
    /// only under Pinned.
    static func group(_ meetings: [LocalMeeting], now: Date = Date(), calendar: Calendar = .current) -> [Self] {
        let today = calendar.startOfDay(for: now)
        func back(_ days: Int) -> Date { calendar.date(byAdding: .day, value: -days, to: today) ?? today }
        let yesterday = back(1), week = back(7), month = back(30)
        let year = calendar.component(.year, from: now)
        var sections = [Self](), index = [String: Int]()
        func add(_ meeting: LocalMeeting, _ id: String, _ title: @autoclosure () -> String) {
            if let position = index[id] {
                sections[position].meetings.append(meeting)
            } else {
                index[id] = sections.count
                sections.append(Self(id: id, title: title(), meetings: [meeting]))
            }
        }
        for meeting in meetings where meeting.pinned { add(meeting, "pinned", "Pinned") }
        for meeting in meetings where !meeting.pinned {
            let started = meeting.started
            if started >= today {
                add(meeting, "today", "Today")
            } else if started >= yesterday {
                add(meeting, "yesterday", "Yesterday")
            } else if started >= week {
                add(meeting, "week", "Previous 7 Days")
            } else if started >= month {
                add(meeting, "month", "Previous 30 Days")
            } else {
                let parts = calendar.dateComponents([.year, .month], from: started)
                add(meeting, "\(parts.year ?? 0)-\(parts.month ?? 0)", parts.year == year
                    ? started.formatted(.dateTime.month(.wide)) : started.formatted(.dateTime.month(.wide).year()))
            }
        }
        return sections
    }
}

extension LocalMeeting {
    /// When this meeting started, as a list row says it: the time alone
    /// under Today and Yesterday, otherwise the day first.
    func when(dated: Bool, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard dated else { return time }
        if calendar.isDate(started, inSameDayAs: now) { return time }
        if calendar.component(.year, from: started) != calendar.component(.year, from: now) {
            return started.formatted(.dateTime.month(.abbreviated).day().year())
        }
        return "\(started.formatted(.dateTime.month(.abbreviated).day())), \(time)"
    }
}
