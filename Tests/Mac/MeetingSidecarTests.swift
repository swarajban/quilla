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

    try write(#"{"title":"Courtyard lighting plan","action_items":[]}"#, MeetingSidecar.insights, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now) == .init(text: "Courtyard lighting plan", source: .insights))
    try write(#"{"title":"Studio sync","participants":["Ari","Lee"]}"#, MeetingSidecar.context, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now) == .init(text: "Studio sync", source: .calendar))
    try write(#"{"title":"  Lighting\nwalkthrough  ","pinned":true}"#, MeetingSidecar.user, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now) == .init(text: "Lighting walkthrough", source: .user))

    try write(#"{"title":"   ","pinned":true}"#, MeetingSidecar.user, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now).source == .calendar)
    try write("not json", MeetingSidecar.context, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now).source == .insights)
    try write(#"["title"]"#, MeetingSidecar.insights, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now).source == .folder)
    try write(#"{"title":42}"#, MeetingSidecar.insights, in: named)
    #expect(MeetingTitle.resolve(in: named, started: fixture.now).source == .folder)

    #expect(MeetingTitle.clean(String(repeating: "a", count: 500))?.count == MeetingTitle.limit)
    #expect(MeetingTitle.clean(" \n\t ") == nil)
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
    try FileManager.default.removeItem(at: older)
    library.rename(older, to: "Gone")
    #expect(library.failure != nil)
}
