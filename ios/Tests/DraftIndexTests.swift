import Foundation
import Testing
@testable import QuillaCore

@Test func draftIndexSearchAndDetailStayReadOnly() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let old = Meeting(title: "Route", startedAt: Date(timeIntervalSince1970: 0), transcript: "Café on the trail",
                      interrupted: true, syncPending: true)
    let new = Meeting(title: "Planning", summary: "Find a map")
    try store.save(old)
    try store.save(new)
    let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
    let before = try files.map { try Data(contentsOf: $0) }
    let index = try await store.index()
    #expect(index.rows.map(\.id) == [new.id, old.id] && !index.unreadable)
    #expect(index.rows.last?.syncPending == true && index.rows.last?.interrupted == true)
    #expect(try await store.index(query: " CAFE ").rows.map(\.id) == [old.id])
    #expect(try await store.index(query: "MAP").rows.map(\.id) == [new.id])
    #expect(try await store.index(query: "route").rows.map(\.id) == [old.id])
    #expect(try await store.index(query: "absent").rows.isEmpty)
    #expect(try await store.open(old.id) == old)
    let after = try files.map { try Data(contentsOf: $0) }
    #expect(before == after)
}

@Test func unreadableAndMismatchedDraftsDoNotShadowTheOriginal() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let meeting = Meeting(title: "Original")
    try store.save(meeting)
    let wrongID = UUID()
    let wrong = store.directory.appendingPathComponent(wrongID.uuidString + ".json")
    try JSONEncoder().encode(meeting).write(to: wrong)
    try Data("bad".utf8).write(to: store.directory.appendingPathComponent("bad.json"))
    let result = try await store.index()
    #expect(result.unreadable && result.rows.map(\.id) == [meeting.id])
    await #expect(throws: CocoaError.self) { try await store.open(wrongID) }
    #expect(try await store.open(meeting.id) == meeting)
}
