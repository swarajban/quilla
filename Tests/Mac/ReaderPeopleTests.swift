import Foundation
import Testing
@testable import quill

@Test func readerHeaderNamesTheFirstPeopleInvited() async throws {
    #expect(ReaderPeople.line([]) == "")
    #expect(ReaderPeople.line(["Ari Lund"]) == "Ari Lund")
    #expect(ReaderPeople.line(["Ari Lund", "Lee Okafor"]) == "Ari Lund, Lee Okafor")
    #expect(ReaderPeople.line(["Ari Lund", "Lee Okafor", "Jo Marsh", "Sam Reyes"]) == "Ari Lund, Lee Okafor +2")

    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning")
    #expect(await ReaderPeople.read(dir).isEmpty)
    try MeetingContext(title: "Courtyard planning", participants: ["Ari Lund", "Lee Okafor", "ari lund", "jo@example.com"]).create(in: dir)
    let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    #expect(await ReaderPeople.read(dir) == ["Ari Lund", "Lee Okafor"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before)
}
