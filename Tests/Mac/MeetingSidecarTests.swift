import Foundation
import Testing
@testable import quill

private func write(_ json: String, _ file: String, in dir: URL) throws {
    try Data(json.utf8).write(to: dir.appendingPathComponent(file))
}

private func listing(_ dir: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
}

@Test func titlePrecedence() throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let named = try fixture.add("weekly studio sync")
    let bare = try fixture.add("", 30)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now) == .init(text: "Weekly studio sync", source: .folder))
    let untitled = MeetingTitle.resolve(in: bare, started: fixture.now)
    #expect(untitled.source == .time && untitled.text.hasPrefix("Meeting at "))
    #expect(MeetingTitle.sidecar(in: named) == nil)

    // No name was typed: the AI title shows, the calendar title outranks it, a rename outranks both.
    try write(#"{"title":"Courtyard lighting plan","action_items":[]}"#, MeetingSidecar.insights, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now) == .init(text: "Courtyard lighting plan", source: .insights))
    try write(#"{"title":"Studio sync","participants":["Ari","Lee"]}"#, MeetingSidecar.context, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now) == .init(text: "Studio sync", source: .calendar))
    try write(#"{"title":"  Lighting\nwalkthrough  ","pinned":true}"#, MeetingSidecar.user, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now) == .init(text: "Lighting walkthrough", source: .user))

    try write(#"{"title":"   ","pinned":true}"#, MeetingSidecar.user, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now).source == .calendar)
    try write("not json", MeetingSidecar.context, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now).source == .insights)
    try write(#"["title"]"#, MeetingSidecar.insights, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now).source == .time)
    try write(#"{"title":42}"#, MeetingSidecar.insights, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now).source == .time)

    // A name a person typed when starting is never replaced by a calendar or AI title, only by a rename.
    try write(#"{"title":"Courtyard lighting plan"}"#, MeetingSidecar.insights, in: named)
    try write(#"{"title":"Studio sync"}"#, MeetingSidecar.context, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now) == .init(text: "Weekly studio sync", source: .folder))
    #expect(MeetingTitle.sidecar(in: named) == nil)
    try write(#"{"title":"Renamed by hand"}"#, MeetingSidecar.user, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now) == .init(text: "Renamed by hand", source: .user))
    #expect(MeetingTitle.sidecar(in: named)?.source == .user)
    try FileManager.default.removeItem(at: named.appendingPathComponent(MeetingSidecar.user))

    #expect(MeetingTitle.clean(String(repeating: "a", count: 500))?.count == MeetingTitle.limit)
    #expect(MeetingTitle.clean(" \n\t ") == nil)
    #expect(MeetingTitle.clean("\u{FEFF}") == nil && MeetingTitle.clean("\u{202E}\u{0}\u{7}") == nil)
    #expect(MeetingTitle.clean("Budget\u{202E}\treview\u{0}  Q3\u{2028}notes") == "Budget review Q3 notes")
    #expect(MeetingTitle.clean("Family 👨‍👩‍👧 call ❤️") == "Family 👨‍👩‍👧 call ❤️")
    try write("{\"title\":\"\u{FEFF}\"}", MeetingSidecar.insights, in: bare)
    #expect(MeetingTitle.resolve(in: bare, started: fixture.now).source == .time)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now, user: MeetingUserData(title: "Typed")).text == "Typed")
    #expect(MeetingTitle.resolve(in: named, started: fixture.now, user: MeetingUserData()).source == .folder)
}

@MainActor @Test func clearingAUserTitleIdenticalToTheCalendarStillUpdatesSync() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("")
    try write(#"{"title":"Local event"}"#, MeetingSidecar.context, in: dir)
    try write(#"{"title":"Generated title"}"#, MeetingSidecar.insights, in: dir)
    try write(#"{"title":"Local event"}"#, MeetingSidecar.user, in: dir)
    let library = MeetingLibrary(root: fixture.root, index: nil)
    library.refresh()
    for _ in 0..<400 where library.loading { try await Task.sleep(for: .milliseconds(10)) }
    var sent = [String]()
    library.titleChanged = { sent.append($1) }
    library.rename(dir, to: "")
    #expect(library.results.first?.title == "Local event")
    #expect(sent == ["Generated title"])
}

@Test func damagedUserDataIsNeverReplaced() throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("board prep")
    let file = dir.appendingPathComponent(MeetingSidecar.user)
    let elsewhere = fixture.root.appendingPathComponent("elsewhere.json")
    try write(#"{"title":"Not this one"}"#, "elsewhere.json", in: fixture.root)
    let damaged: [(String, () throws -> Void)] = [
        ("truncated", { try Data(#"{"title":"Board prep","pinned":true,"color":"rust","later":{"n":1}"#.utf8).write(to: file) }),
        ("an array", { try Data(#"["title"]"#.utf8).write(to: file) }),
        ("empty", { try Data().write(to: file) }),
        ("oversized", { try Data(("{\"title\":\"x\",\"pad\":\"" + String(repeating: "p", count: 1 << 20) + "\"}").utf8).write(to: file) }),
        ("a link", { try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere) }),
        ("a folder", { try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false) }),
    ]
    for (name, make) in damaged {
        try make()
        let before = try? Data(contentsOf: file)
        #expect(throws: MeetingUserData.Damaged.self, "\(name)") { try MeetingUserData.update(in: dir) { $0.pinned = true } }
        #expect(throws: MeetingUserData.Damaged.self, "\(name)") { try MeetingUserData.update(in: dir) { $0.title = "" } }
        #expect((try? Data(contentsOf: file)) == before, "\(name)")
        #expect(!MeetingSidecar.missing(MeetingSidecar.user, in: dir) && MeetingUserData.read(in: dir) == MeetingUserData(), "\(name)")
        try FileManager.default.removeItem(at: file)
    }
    #expect(try Data(contentsOf: elsewhere) == Data(#"{"title":"Not this one"}"#.utf8))
    #expect(try MeetingUserData.update(in: dir) { $0.pinned = true } == MeetingUserData(pinned: true))
}

@Test func userDataIsAdditiveAndReversible() throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("budget review")
    try fixture.save(turns, in: dir)
    let meta = try Data(contentsOf: dir.appendingPathComponent("meta.json"))
    let transcript = try Data(contentsOf: dir.appendingPathComponent("transcript.json"))
    let original = try listing(dir)
    #expect(MeetingUserData.read(in: dir) == MeetingUserData())

    try MeetingUserData.update(in: dir) { _ in }
    #expect(try listing(dir) == original)

    #expect(try MeetingUserData.update(in: dir) { $0.title = " Q3 budget review " }
        == MeetingUserData(title: "Q3 budget review"))
    #expect(try listing(dir) == (original + [MeetingSidecar.user]).sorted())
    try MeetingUserData.update(in: dir) { $0.pinned = true }
    #expect(MeetingUserData.read(in: dir) == MeetingUserData(title: "Q3 budget review", pinned: true))

    try write(#"{"title":"Q3 budget review","pinned":true,"color":"rust","later":{"n":1}}"#, MeetingSidecar.user, in: dir)
    try MeetingUserData.update(in: dir) { $0.title = "" }
    let kept = try #require(MeetingSidecar.object(MeetingSidecar.user, in: dir))
    #expect(kept["title"] == nil && kept["pinned"] as? Bool == true && kept["color"] as? String == "rust")
    #expect((kept["later"] as? [String: Any])?["n"] as? Int == 1)

    try write(#"{"pinned":true}"#, MeetingSidecar.user, in: dir)
    try MeetingUserData.update(in: dir) { $0.pinned = false }
    #expect(try listing(dir) == original)
    #expect(try Data(contentsOf: dir.appendingPathComponent("meta.json")) == meta)
    #expect(try Data(contentsOf: dir.appendingPathComponent("transcript.json")) == transcript)

    let target = fixture.root.appendingPathComponent("elsewhere.json")
    try write(#"{"title":"Not this one"}"#, "elsewhere.json", in: fixture.root)
    try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(MeetingSidecar.user), withDestinationURL: target)
    #expect(MeetingUserData.read(in: dir) == MeetingUserData())
    try FileManager.default.removeItem(at: dir.appendingPathComponent(MeetingSidecar.user))
    try Data(count: (1 << 20) + 1).write(to: dir.appendingPathComponent(MeetingSidecar.insights))
    #expect(MeetingTitle.sidecar(in: dir) == nil)
}

@MainActor @Test func renameAndPinInTheLibrary() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let older = try fixture.add("First", 2)
    let newer = try fixture.add("", 1)
    try write(#"{"title":"Design review"}"#, MeetingSidecar.context, in: newer)
    try write(#"{"title":"Roadmap","pinned":true}"#, MeetingSidecar.user, in: older)
    let scanned = try await LocalMeeting.scan(fixture.root)
    #expect(scanned.map(\.title) == ["Design review", "Roadmap"])
    #expect(scanned.map(\.pinned) == [false, true] && scanned.map(\.renamed) == [false, true])
    #expect(try await LocalMeeting.search(scanned, for: "roadmap")[older] == .title)
    #expect(try await LocalMeeting.search(scanned, for: "first")[older] == .title)

    let library = MeetingLibrary(root: fixture.root)
    library.refresh()
    for _ in 0..<200 where library.loading { try await Task.sleep(for: .milliseconds(25)) }
    #expect(library.results.map(\.title) == ["Roadmap", "Design review"])
    library.rename(newer, to: "Design review with Ari")
    library.setPinned(newer, true)
    library.setPinned(older, false)
    #expect(library.results.map(\.title) == ["Design review with Ari", "Roadmap"])
    #expect(library.results.map(\.pinned) == [true, false] && library.failure == nil)
    #expect(MeetingUserData.read(in: newer) == MeetingUserData(title: "Design review with Ari", pinned: true))
    library.rename(newer, to: "  ")
    #expect(library.results.first?.title == "Design review" && library.results.first?.renamed == false)
    library.rename(older, to: "")
    #expect(library.results.last?.title == "First")
    #expect(!FileManager.default.fileExists(atPath: older.appendingPathComponent(MeetingSidecar.user).path))

    library.rename(fixture.root.appendingPathComponent("missing"), to: "Nothing")
    #expect(library.failure == nil)

    try write(#"{"title":"Kept","pinned":true"#, MeetingSidecar.user, in: older)
    library.setPinned(older, true)
    #expect(library.failure?.contains("user.json") == true && library.results.last?.pinned == false)
    #expect(try Data(contentsOf: older.appendingPathComponent(MeetingSidecar.user)) == Data(#"{"title":"Kept","pinned":true"#.utf8))
    try FileManager.default.removeItem(at: older.appendingPathComponent(MeetingSidecar.user))
    library.failure = nil

    try FileManager.default.removeItem(at: older)
    library.rename(older, to: "Gone")
    #expect(library.failure != nil)
}

@MainActor @Test func renameAndPinAroundRecordingAndSearch() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let roadmap = try fixture.add("roadmap", 2)
    try fixture.save(turns, in: roadmap)
    let other = try fixture.add("signage", 5)
    try fixture.save(turns, in: other)
    let library = MeetingLibrary(root: fixture.root, index: LibraryIndex(at: fixture.root.appendingPathComponent(".cache/index.sqlite")))
    func settled() async throws {
        for _ in 0..<400 where library.loading || library.searching { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!library.loading && !library.searching)
    }
    library.refresh()
    try await settled()
    var renames = [String]()
    library.titleChanged = { renames.append($1) }
    library.rename(roadmap, to: "Roadmap with Priya")
    library.setPinned(roadmap, true)

    // Resuming a renamed meeting keeps its title and pin while it records.
    library.started(LocalMeeting(id: roadmap, started: fixture.now, duration: 0, meet: false), stream: nil)
    #expect(library.selected?.title == "Roadmap with Priya" && library.live?.meeting.pinned == true)
    // The meeting being recorded can be renamed: saved, shown, announced.
    library.rename(roadmap, to: "Roadmap and hiring")
    #expect(library.selected?.title == "Roadmap and hiring" && library.failure == nil)
    #expect(MeetingUserData.read(in: roadmap) == MeetingUserData(title: "Roadmap and hiring", pinned: true))
    #expect(renames == ["Roadmap with Priya", "Roadmap and hiring"])
    // Stopping lists it at once, so the reader never loses its meeting to a spinner.
    library.stopped(processing: false)
    #expect(library.selected?.id == roadmap && library.selected?.title == "Roadmap and hiring")
    #expect(library.results.map(\.id) == [roadmap, other])
    try await settled()
    #expect(library.selected?.duration == 34 * 60 && library.results.map(\.id) == [roadmap, other])

    // A pin changes nothing searchable: results stay as they are, with no new search.
    library.query = "canopy"
    try await settled()
    #expect(library.results.count == 2)
    library.setPinned(other, true)
    #expect(!library.searching && library.results.count == 2 && library.results.allSatisfy(\.pinned))
    library.setPinned(other, false)
    library.query = ""

    // A folder removed in Finder leaves the list when it is opened, or when Quilla comes back to the front.
    library.select(roadmap)
    try FileManager.default.removeItem(at: other)
    library.select(other)
    #expect(library.results.map(\.id) == [roadmap] && library.selection == roadmap && library.failure == nil)
    let added = try fixture.add("lighting", 1)
    library.refresh(quietly: true)
    try await settled()
    for _ in 0..<400 where library.results.count != 2 || library.document == nil {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(library.results.map(\.id) == [roadmap, added] && library.selection == roadmap)
    try #require(library.document != nil)
    let document = library.document
    library.refresh(quietly: true)
    try await Task.sleep(for: .milliseconds(150))
    #expect(library.results.map(\.id) == [roadmap, added] && (document == nil) == (library.document == nil))
}
