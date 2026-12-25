import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import QuillaCore

private let connection = Connection(server: "https://library.example.test/base/", token: "test-device")!
private let id = UUID(uuidString: "04b95d18-1ca3-48de-9e9a-0b534d735d24")!
private let entry = #""id":"04b95d18-1ca3-48de-9e9a-0b534d735d24","title":"Route","startedAt":"2026-06-01T09:45:00.125Z","durationMs":120000,"source":"mac""#

private func reply(_ request: URLRequest, _ body: String, status: Int = 200) -> (Data, URLResponse) {
    #expect(request.url?.query == nil)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-device")
    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
}

@Test func readsOnlyTheSelectedMeetingAndIgnoresHTML() async throws {
    let library = Library(connection: connection) { request in
        #expect(request.url?.absoluteString == "https://library.example.test/base/api/read")
        let body = try JSONDecoder().decode([String: String].self, from: request.httpBody!)
        #expect(body == ["id": id.uuidString.lowercased()])
        return reply(request, """
            {\(entry),"transcript":"Talk","summary":"# Plan","html":"ignored","notes":"Bring a map",
             "actionItems":[{"text":"Walk","owner":"Taylor","due":"Friday"},{"text":"Sketch"}]}
            """)
    }
    let result = try await library.read(id)
    #expect(result.entry.id == id && result.entry.source == .mac)
    #expect(result.entry.startedAt.ISO8601Format(.iso8601) == "2026-06-01T09:45:00Z")
    #expect(result.transcript == "Talk" && result.summary == "# Plan" && result.notes == "Bring a map")
    #expect(result.actionItems.first?.due == "Friday" && result.actionItems.last?.owner == nil)
    #expect(result.sections.map(\.title) == ["Summary", "Action items", "Notes", "Transcript"])
    #expect(await result.sections[1].lines(matching: "taylor") == ["- Walk — Taylor · Friday"])
    #expect(await result.sections[2].lines(matching: "Taylor") == [])
    let mismatch = Library(connection: connection) { reply($0, "{\(entry),\"transcript\":\"Other\"}") }
    await #expect(throws: LibraryError.invalidResponse) { try await mismatch.read(UUID()) }
}

@Test func olderSavedTextAndWholeSecondTimes() async throws {
    let library = Library(connection: connection) { request in
        let header = entry.replacingOccurrences(of: ".125Z", with: "Z")
        return reply(request, "{\(header),\"transcript\":\"Talk\",\"summary\":null}")
    }
    let result = try await library.read(id)
    #expect(result.notes == nil && result.summary == nil && result.actionItems.isEmpty)
    #expect(result.sections.map(\.title) == ["Transcript"])
}

@Test @MainActor func libraryPagesUseReturnedCursorAndDeduplicateInserts() async throws {
    let library = Library(connection: connection) { request in
        #expect(request.url?.absoluteString == "https://library.example.test/base/api/list")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
        let offset = body["offset"] as! Int
        #expect(body == ["query": "walk", "limit": 25, "offset": offset, "source": "mac"] as NSDictionary)
        if offset == 0 {
            return reply(request, "{\"meetings\":[{\(entry),\"excerpt\":\"walk\"}],\"nextOffset\":25}")
        }
        #expect(offset == 25)
        let other = entry.replacingOccurrences(of: "04b95d18", with: "24b95d18")
        return reply(request, "{\"meetings\":[{\(entry)},{\(other)}],\"nextOffset\":null}")
    }
    let feed = LibraryFeed()
    let search = LibrarySearch(query: "walk", source: .mac)
    await feed.load(search, library: library)
    #expect(feed.entries.first?.excerpt == "walk" && feed.nextOffset == 25)
    await feed.load(search, library: library, more: true)
    #expect(feed.entries.count == 2 && feed.nextOffset == nil && !feed.loading)
}

@Test func libraryRejectsInvalidCursorsAndOverlongQueries() async {
    let library = Library(connection: connection) { request in
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
        #expect(body == ["query": "", "limit": 25, "offset": 0] as NSDictionary)
        return reply(request, "{\"meetings\":[{\(entry)}],\"nextOffset\":0}")
    }
    await #expect(throws: LibraryError.invalidResponse) { try await library.list(LibrarySearch()) }
    await #expect(throws: LibraryError.status(400)) {
        try await library.list(LibrarySearch(query: String(repeating: "a", count: 201)))
    }
}

@Test(arguments: [401, 403, 404, 429, 503]) @MainActor
func readFailuresDoNotEchoResponsesOrRetry(_ status: Int) async {
    let library = Library(connection: connection) { reply($0, "private detail", status: status) }
    let feed = LibraryFeed()
    await feed.load(LibrarySearch(), library: library)
    #expect(feed.error?.contains("private detail") == false && feed.entries.isEmpty)
    #expect(feed.error == LibraryError.readHint(for: LibraryError.status(status)))
    #expect(feed.loading == false)
}

@Test @MainActor func lateResultsCannotOverwriteCurrentLibrarySearch() async throws {
    let gate = AsyncStream<Void>.makeStream()
    let started = AsyncStream<Void>.makeStream()
    let slow = Library(connection: connection) { request in
        started.continuation.yield()
        for await _ in gate.stream { break }
        return reply(request, "{\"meetings\":[{\(entry)}],\"nextOffset\":25}")
    }
    let fast = Library(connection: connection) { request in
        reply(request, #"{"meetings":[],"nextOffset":null}"#)
    }
    let feed = LibraryFeed()
    let task = Task { await feed.load(LibrarySearch(), library: slow) }
    for await _ in started.stream { break }
    let search = LibrarySearch(query: "other")
    await feed.load(search, library: fast)
    gate.continuation.finish()
    await task.value
    #expect(feed.entries.isEmpty && feed.nextOffset == nil && feed.search == search)
    #expect(feed.error == nil && !feed.loading)
}
