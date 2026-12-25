import Foundation
import Testing
@testable import quill

private actor FakeCalendar: CalendarSource {
    let events: [CalendarMeeting]
    private(set) var requests = 0
    private(set) var reads = 0
    private var pending: CheckedContinuation<Void, Never>?
    var waitForRead: Bool

    init(_ events: [CalendarMeeting] = [], waitForRead: Bool = false) {
        self.events = events
        self.waitForRead = waitForRead
    }

    func requestAccess() -> Bool {
        requests += 1
        return false
    }

    func meetings(from start: Date, to end: Date) async -> [CalendarMeeting] {
        reads += 1
        if waitForRead { await withCheckedContinuation { pending = $0 } }
        return events
    }

    func release() { pending?.resume(); pending = nil }
}

private let instant = Date(timeIntervalSince1970: 1_800_000_000)

private func event(_ id: String, offset: TimeInterval = 0, details: [String] = []) -> CalendarMeeting {
    CalendarMeeting(item: id, start: instant.addingTimeInterval(offset),
                    end: instant.addingTimeInterval(offset + 1800), title: id,
                    participants: [], callDetails: details)!
}

@MainActor @Test func calendarChoiceNeedsUnambiguousOrExplicitSelection() async {
    let call = event("Call", details: ["https://zoom.us/j/123"])
    let other = event("Other")
    let later = event("Later", offset: 3600)
    let agenda = await CalendarAgenda.load(from: FakeCalendar([call, other, later]), now: instant)
    let choice = CalendarChoice(agenda: agenda, now: instant)
    #expect(choice.selected == nil)
    choice.selection = other.id
    #expect(choice.confirmed(in: agenda, now: instant, customName: " ") == other.context)
    #expect(choice.confirmed(in: agenda, now: instant, customName: "Custom") == nil)
    #expect(choice.confirmed(in: agenda, now: other.end, customName: "") == nil)
    #expect(choice.confirmed(in: CalendarAgenda(), now: instant, customName: "") == nil)
    #expect(CalendarChoice(agenda: agenda, now: instant, preferred: later.id).selected == later)
    let single = await CalendarAgenda.load(from: FakeCalendar([call]), now: instant)
    let suggested = CalendarChoice(agenda: single, now: instant)
    #expect(suggested.selected == call)
    suggested.selection = nil
    #expect(suggested.confirmed(in: single, now: instant, customName: "") == nil)
    let noCall = await CalendarAgenda.load(from: FakeCalendar([other]), now: instant)
    #expect(CalendarChoice(agenda: noCall, now: instant).selected == nil)
}

@Test func calendarFiltersBeforeSaving() {
    func candidate(allDay: Bool = false, declined: Bool = false, cancelled: Bool = false,
                   title: String = "Team", duration: TimeInterval = 60) -> CalendarMeeting? {
        CalendarMeeting(item: "id", start: instant, end: instant.addingTimeInterval(duration),
                        title: title, participants: [], allDay: allDay, cancelled: cancelled, declined: declined)
    }
    #expect(candidate(allDay: true) == nil)
    #expect(candidate(declined: true) == nil)
    #expect(candidate(cancelled: true) == nil)
    #expect(candidate(title: "\n ") == nil)
    #expect(candidate(duration: 0) == nil)
    #expect(candidate() != nil)
}

@Test func calendarOverlapsAndRecurrences() async {
    let current = event("Planning", offset: -120)
    let call = event("Review", offset: 300, details: ["Meet: https://meet.google.com/abc-defg-hij"])
    let later = event("Review", offset: 7200)
    let source = FakeCalendar([later, event("Past", offset: -1800), event("Tomorrow", offset: 86400),
                               current, call, call, event("Outside", offset: 301)])
    let agenda = await CalendarAgenda.load(from: source, now: instant)
    #expect(agenda.meetings.count == 4)
    #expect(agenda.choices(at: instant) == [call, current])
    #expect(agenda.next(at: instant) == call)
    #expect(agenda.next(at: instant.addingTimeInterval(302)) == later)
    #expect(agenda.choices(at: later.start) == [later])
    #expect(agenda.next(at: later.end) == nil)
    let empty = await CalendarAgenda.load(from: FakeCalendar(), now: instant)
    #expect(empty.next(at: instant) == nil)
}

@Test func calendarUsesAbsoluteTimeAcrossDST() async throws {
    let iso = ISO8601DateFormatter()
    let first = try #require(iso.date(from: "2026-11-01T01:58:00-07:00"))
    let second = try #require(iso.date(from: "2026-11-01T01:02:00-08:00"))
    let meeting = try #require(CalendarMeeting(item: "repeat", start: second,
        end: second.addingTimeInterval(600), title: "Studio", participants: []))
    let agenda = await CalendarAgenda.load(from: FakeCalendar([meeting]), now: first)
    #expect(agenda.choices(at: first) == [meeting])
}

@Test func recognizesConferenceLinksNotHostLookalikes() {
    for url in ["https://meet.google.com/abc-defg-hij", "https://example.zoom.us/j/1234?pwd=test",
                "https://teams.microsoft.com/l/meetup-join/ABC", "https://teams.live.com/meet/123"] {
        #expect(event("Call", details: ["Join:\n\(url)"]).hasCall)
    }
    for url in ["Zoom", "meet.google.com", "https://notzoom.us/j/123", "https://zoom.us.example.org/j/123",
                "https://teams.microsoft.com/", "https://meet.google.com@example.org/abc-defg-hij"] {
        #expect(!event("Not a call", details: [url]).hasCall)
    }
}

@MainActor @Test func calendarConsentDenialAndRevocation() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let source = FakeCalendar([event("Studio")])
    var granted = false
    let model = CalendarSuggestions(defaults: defaults, source: source, authorized: { granted })
    await model.refresh(now: instant)
    #expect(!model.enabled)
    #expect(await source.requests == 0)
    #expect(await source.reads == 0)
    await model.enable()
    #expect(model.denied)
    #expect(await source.requests == 1)
    #expect(await source.reads == 0)
    granted = true
    await model.refresh(now: instant)
    #expect(model.agenda.meetings.count == 1)
    granted = false
    #expect(model.agenda.meetings.isEmpty)
    await model.refresh(now: instant)
    #expect(model.denied)
    #expect(await source.requests == 1)
    model.disable()
    let reopened = CalendarSuggestions(defaults: defaults, source: source, authorized: { true })
    #expect(!reopened.enabled)
}

@MainActor @Test func calendarSummaryRequiresCurrentAndPinnedConsent() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = CalendarSuggestions(defaults: defaults, source: FakeCalendar(), authorized: { true })
    await model.enable()
    #expect(model.summaryConsent == nil)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func metadata(_ policy: String, _ destination: String) throws {
        let values: [String: Any] = ["files": [String: String](), "transcription_policy": policy,
                                     "summary_destination": destination]
        try JSONSerialization.data(withJSONObject: values).write(to: dir.appendingPathComponent("meta.json"))
    }
    func context(granted: Bool = true, destination: SummaryDestination = .xai) -> SummaryContext? {
        CalendarSummary.context(in: dir, defaults: defaults, authorized: { granted }, current: { destination })
    }
    var local = MeetingContext(title: "Studio", participants: ["Casey"])
    try local.create(in: dir)
    try metadata("xai", "xai")
    model.shareWithSummaries(true)
    #expect(context() == nil)
    try FileManager.default.removeItem(at: dir.appendingPathComponent("context.json"))
    local.summaryConsent = model.summaryConsent
    try local.create(in: dir)
    #expect(context() == SummaryContext(title: "Studio", participants: ["Casey"]))
    EngineAccess.$scoped.withValue(true) {
        #expect(context() == nil)
    }
    #expect(context(granted: false) == nil)
    #expect(context(destination: .anthropic) == nil)
    let active = ActiveCaptures.begin(dir)
    #expect(context() == nil)
    active.end()
    try metadata("recordOnly", "xai")
    #expect(context() == nil)
    try metadata("xai", "disabled")
    #expect(context(destination: .disabled) == nil)
    try Data(#"{"files":{},"transcription_policy":"xai"}"#.utf8).write(to: dir.appendingPathComponent("meta.json"))
    #expect(context() == nil)
    try metadata("xai", "xai")
    model.shareWithSummaries(false)
    #expect(context() == nil)
    model.shareWithSummaries(true)
    #expect(context() == nil)
    model.disable()
    #expect(CalendarSuggestions.currentConsent(defaults) == nil)
}

@MainActor @Test func disableDuringCalendarReadDropsResult() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let source = FakeCalendar([event("Studio")], waitForRead: true)
    let model = CalendarSuggestions(defaults: defaults, source: source, authorized: { true })
    let work = Task { await model.enable() }
    while await source.reads == 0 { await Task.yield() }
    model.disable()
    await source.release()
    await work.value
    #expect(!model.enabled)
    #expect(model.agenda.meetings.isEmpty)
}

@Test func calendarSidecarContainsOnlyDisplayContextAndNeverOverwrites() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    #expect(MeetingContext.read(in: dir) == nil)
    let meeting = try #require(CalendarMeeting(item: "not persisted", start: instant,
        end: instant.addingTimeInterval(60), title: " Studio\n review guest@example.org https://zoom.us/j/123 ",
        participants: [" Casey ", "casey", "guest@example.org", "https://example.org", " Lee "],
        callDetails: ["https://zoom.us/j/123"]))
    try meeting.context.create(in: dir)
    let url = dir.appendingPathComponent("context.json")
    let data = try Data(contentsOf: url)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(json.keys) == ["title", "participants"])
    #expect(json["title"] as? String == "Studio review")
    #expect(json["participants"] as? [String] == ["Casey", "Lee"])
    #expect(MeetingTitle.sidecar(in: dir) == .init(text: "Studio review", source: .calendar))
    #expect(throws: (any Error).self) { try event("Other").context.create(in: dir) }
    #expect(MeetingContext.read(in: dir) == meeting.context)
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["context.json"])
    try Data("bad".utf8).write(to: url)
    #expect(MeetingContext.read(in: dir) == nil)
    try (data + Data(repeating: 32, count: 1_000_001)).write(to: url)
    #expect(MeetingContext.read(in: dir) == nil)
    let target = dir.appendingPathComponent("other")
    try data.write(to: target)
    try fm.removeItem(at: url)
    try fm.createSymbolicLink(at: url, withDestinationURL: target)
    #expect(MeetingContext.read(in: dir) == nil)
}

@Test func calendarRejectsLinkOnlyAndAddressOnlyTitles() {
    for title in ["https://zoom.us/j/123", "guest@example.org", "meet.google.com/abc-defg-hij",
                  "WWW.example.org/abc", "teams.microsoft.com/l/meetup-join/test"] {
        #expect(MeetingContext(title: title, participants: []).title == nil)
    }
}

@Test func calendarInviteTextCannotReorderTheReader() {
    let context = MeetingContext(title: "Design\u{202e} review\u{0}", participants: [
        "C\u{07}asey\u{200b}", "\u{2066}Lee\u{202e}", "h\u{200b}ttps://example.org", "\u{200b}"
    ])
    #expect(context.title == "Design review")
    #expect(context.participants == ["Casey", "Lee"])
}
