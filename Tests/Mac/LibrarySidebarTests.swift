import Foundation
import Testing
@testable import quill

@MainActor private func listed(_ library: MeetingLibrary) async throws {
    for _ in 0..<400 where library.loading || library.searching { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!library.loading && !library.searching)
}

@Test func sectionsGroupByDayAndPin() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 16, minute: 30)))
    func meeting(_ name: String, daysAgo: Int, hour: Int = 10, pinned: Bool = false) -> LocalMeeting {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: now)!
        let started = calendar.date(bySettingHour: hour, minute: 5, second: 0, of: day)!
        var result = LocalMeeting(id: URL(fileURLWithPath: "/tmp/quilla-sections/\(name)"), started: started, duration: 60, meet: false)
        result.pinned = pinned
        return result
    }
    let meetings = [meeting("late", daysAgo: 0, hour: 15), meeting("early", daysAgo: 0, hour: 0), meeting("yesterday", daysAgo: 1, hour: 23),
                    meeting("pinned-week", daysAgo: 3, pinned: true), meeting("week", daysAgo: 7), meeting("month", daysAgo: 8),
                    meeting("month-edge", daysAgo: 30), meeting("november", daysAgo: 31), meeting("november-2", daysAgo: 40),
                    meeting("pinned-old", daysAgo: 400, pinned: true), meeting("last-year", daysAgo: 400)]
    let sections = LibrarySection.group(meetings, now: now, calendar: calendar)
    #expect(sections.map(\.title) == ["Pinned", "Today", "Yesterday", "Previous 7 Days", "Previous 30 Days", "November", "November 2025"])
    #expect(sections.map { $0.meetings.map(\.id.lastPathComponent) } == [
        ["pinned-week", "pinned-old"], ["late", "early"], ["yesterday"], ["week"], ["month", "month-edge"],
        ["november", "november-2"], ["last-year"]])
    #expect(Set(sections.map(\.id)).count == sections.count)
    #expect(sections.map(\.dated) == [true, false, false, true, true, true, true])
    #expect(LibrarySection.group([], now: now, calendar: calendar).isEmpty)

    let time = meetings[0].time
    #expect(meetings[0].when(dated: false, now: now, calendar: calendar) == time)
    #expect(meetings[0].when(dated: true, now: now, calendar: calendar) == time)
    let older = meetings[7].when(dated: true, now: now, calendar: calendar)
    #expect(older.hasSuffix(", \(meetings[7].time)") && older.contains("23"))
    let ancient = meetings[10].when(dated: true, now: now, calendar: calendar)
    #expect(ancient.contains("2025") && !ancient.contains(meetings[10].time))
}

@MainActor @Test func pinningTrashAndTypeSelect() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let recent = try fixture.add("Budget review")
    let middle = try fixture.add("Åsa onboarding", 2)
    let oldest = try fixture.add("Courtyard cinema planning", 50)
    try fixture.save(turns, in: oldest)
    let remembered = fixture.root.appendingPathComponent("selection.txt")
    let trashed = fixture.root.appendingPathComponent(".trash", isDirectory: true)
    try FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: false)
    func library(index: Bool = false) throws -> MeetingLibrary {
        let store = index ? LibraryIndex(at: fixture.root.appendingPathComponent(".cache/index.sqlite")) : nil
        #expect(index == (store != nil))
        let library = MeetingLibrary(root: fixture.root, index: store)
        library.restoring = try? String(contentsOf: remembered, encoding: .utf8)
        library.remember = { try? Data(($0 ?? "").utf8).write(to: remembered) }
        library.recycle = { try FileManager.default.moveItem(at: $0, to: trashed.appendingPathComponent($0.lastPathComponent)) }
        return library
    }
    let first = try library(index: true)
    first.refresh()
    try await listed(first)
    #expect(first.selection == recent && first.sections.first?.id == "today")
    #expect(!FileManager.default.fileExists(atPath: remembered.path))

    first.setPinned(oldest, true)
    #expect(first.sections.first?.title == "Pinned" && first.results.map(\.id) == [oldest, recent, middle])
    first.move(1)
    #expect(first.selection == middle)
    first.move(-1)
    first.move(-1)
    #expect(first.selection == oldest)
    first.typeSelect("asa")
    #expect(first.selection == middle)
    first.typeSelect("bud")
    #expect(first.selection == recent)
    first.typeSelect("zzz")
    #expect(first.selection == recent)
    first.typeSelect("COURT")
    #expect(first.selection == oldest)
    #expect(try String(contentsOf: remembered, encoding: .utf8) == oldest.lastPathComponent)

    let second = try library()
    second.refresh()
    try await listed(second)
    #expect(second.selection == oldest && second.restoring == nil)
    second.renaming = oldest
    second.select(middle)
    #expect(second.renaming == nil)

    first.query = "canopy"
    try await listed(first)
    #expect(first.sections.map(\.title) == ["1 result"] && first.results.map(\.id) == [oldest])
    first.query = ""
    #expect(first.sections.first?.title == "Pinned")

    first.processing.insert(recent.lastPathComponent)
    #expect(first.trashBlocker(first.results[1]) != nil)
    first.trash(recent)
    #expect(first.results.count == 3 && FileManager.default.fileExists(atPath: recent.path))
    first.processing.removeAll()
    first.started(LocalMeeting(id: middle, started: fixture.now, duration: 0, meet: false), stream: nil)
    #expect(first.trashBlocker(first.live!.meeting) != nil && !first.results.contains { $0.id == middle })
    first.stopped(processing: false)
    try await listed(first)
    #expect(first.trashNote(first.results[0]).contains("Trash") && !first.trashNote(first.results[0]).contains("web library"))
    try Data("{}".utf8).write(to: oldest.appendingPathComponent("library-sync.json"))
    #expect(first.trashNote(first.results[0]).contains("Not removed: the copy already synced to your web library"))
    let vault = fixture.root.appendingPathComponent(".vault", isDirectory: true)
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: false)
    first.notesMirror = { vault.appendingPathComponent("quill-summary-\($0).md") }
    #expect(!first.trashNote(first.results[0]).contains("notes folder"))
    let mirror = vault.appendingPathComponent("quill-summary-\(oldest.lastPathComponent).md")
    try Data("mirrored".utf8).write(to: mirror)
    #expect(first.trashNote(first.results[0]).hasSuffix("and the summary copy in your notes folder (\(mirror.lastPathComponent))."))
    first.notesMirror = { _ in nil }
    #expect(!first.trashNote(first.results[0]).contains("notes folder"))
    first.notesMirror = { vault.appendingPathComponent("quill-summary-\($0).md") }

    // Work the engine still has queued or in flight for a folder blocks the Trash; so does nothing else.
    var forgotten = [String]()
    first.removed = { forgotten.append($0.lastPathComponent) }
    first.busy = { $0 == recent.lastPathComponent }
    #expect(first.trashBlocker(first.results[1])?.contains("syncing") == true && first.trashBlocker(first.results[0]) == nil)
    first.trash(recent)
    #expect(FileManager.default.fileExists(atPath: recent.path) && forgotten.isEmpty)
    first.busy = { _ in false }

    first.select(recent)
    first.resumable = recent
    first.trash(recent)
    #expect(first.results.map(\.id) == [oldest, middle] && first.selection == middle && first.resumable == nil)
    #expect(!FileManager.default.fileExists(atPath: recent.path))
    #expect(FileManager.default.fileExists(atPath: trashed.appendingPathComponent(recent.lastPathComponent).path))
    #expect(first.failure == nil && forgotten == [recent.lastPathComponent])
    first.trash(middle)
    #expect(first.selection == oldest && forgotten.count == 2)
    first.query = "canopy"
    try await listed(first)
    first.recycle = { _ in throw CocoaError(.fileWriteNoPermission) }
    first.trash(oldest)
    #expect(first.results.map(\.id) == [oldest] && first.failure?.contains("Courtyard cinema planning") == true)
    first.recycle = { try FileManager.default.removeItem(at: $0) }
    first.trash(oldest)
    #expect(first.results.isEmpty && first.selection == nil && first.sections.isEmpty)
    // The notes-folder copy is named in the confirmation and never deleted by Quilla.
    #expect(try Data(contentsOf: mirror) == Data("mirrored".utf8) && forgotten.count == 3)
    first.refresh()
    try await listed(first)
    #expect(first.results.isEmpty)
}

@MainActor @Test func unlistedRecordingsAreOfferedNeverProcessed() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let listed = try fixture.add("Budget review")
    let lost = fixture.root.appendingPathComponent("2026-11-02-0915-lost-recording", isDirectory: true)
    try FileManager.default.createDirectory(at: lost, withIntermediateDirectories: false)
    try Data("audio".utf8).write(to: lost.appendingPathComponent("mic.caf"))
    let candidate = MeetingRecovery.Candidate(dir: lost, started: fixture.now.addingTimeInterval(-86_400), audio: ["mic.caf"],
                                              liveWords: 1240, interrupted: false)
    let already = MeetingRecovery.Candidate(dir: listed, started: fixture.now, audio: ["mic.caf"], liveWords: 0, interrupted: false)
    let calls = fixture.root.appendingPathComponent("calls.txt")
    let library = MeetingLibrary(root: fixture.root, index: nil)
    library.findUnlisted = { _ in [candidate, already] }
    library.rebuild = { dir in
        try Data(dir.lastPathComponent.utf8).write(to: calls)
        let meta: [String: Any] = ["started": ISO8601DateFormatter().string(from: candidate.started), "duration_seconds": 600]
        try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
        return []
    }
    func settle(_ ready: () -> Bool) async throws {
        for _ in 0..<400 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(ready())
    }
    library.refresh()
    try await settle { !library.loading && library.unlisted == [candidate] }
    // Finding it changes nothing: no details written, nothing added to the list, nothing run.
    #expect(try FileManager.default.contentsOfDirectory(atPath: lost.path) == ["mic.caf"])
    #expect(library.results.map(\.id) == [listed] && !FileManager.default.fileExists(atPath: calls.path))

    library.showingUnlisted = true
    library.readOnly = true
    library.recover(candidate)
    #expect(library.recoveryFailure?.contains("read-only") == true && library.recovering == nil)
    #expect(!FileManager.default.fileExists(atPath: calls.path))
    library.readOnly = false

    library.rebuild = { _ in throw MeetingRecovery.Failure.notRecoverable }
    library.recover(candidate)
    #expect(library.recovering == lost)
    try await settle { library.recovering == nil }
    #expect(library.recoveryFailure == MeetingRecovery.Failure.notRecoverable.errorDescription && library.unlisted == [candidate])
    #expect(library.showingUnlisted && library.results.map(\.id) == [listed])

    library.rebuild = { dir in
        try Data(dir.lastPathComponent.utf8).write(to: calls)
        let meta: [String: Any] = ["started": ISO8601DateFormatter().string(from: candidate.started), "duration_seconds": 600]
        try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
        return []
    }
    library.findUnlisted = { _ in [] }
    library.recover(candidate)
    try await settle { library.recovering == nil && !library.loading && library.selection == lost }
    #expect(library.results.map(\.id) == [listed, lost] && library.unlisted.isEmpty && !library.showingUnlisted)
    #expect(library.recoveryFailure == nil)
    #expect(try String(contentsOf: calls, encoding: .utf8) == lost.lastPathComponent)
    #expect(library.selected?.title == "Lost recording")
    #expect(library.recoveryNotice?.contains("10:00") == true)
    library.select(listed)
    #expect(library.recoveryNotice == nil)
}
