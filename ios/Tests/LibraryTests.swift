import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import QuillaCore

private let connection = Connection(server: "https://library.example.test/base/", token: "test-device")!

private func response(_ request: URLRequest, status: Int = 200, body: String = "") -> (Data, URLResponse) {
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    return (Data(body.utf8), response)
}

@Test func rejectsInsecureSettings() {
    for url in ["http://example.test", "example.test", "https://", "https://u:p@example.test",
                "https://example.test/?token=bad", "https://example.test/#frag"] {
        #expect(Connection(server: url, token: "test") == nil)
    }
    #expect(Connection(server: "https://example.test", token: "bad\r\ntoken") == nil)
    #expect(Connection(server: "https://example.test", token: "  ") == nil)
}

@Test func stableRetryAfterRelaunch() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let meeting = Meeting(title: "Plan", startedAt: Date(timeIntervalSince1970: 0),
                          durationMs: 2345, transcript: "[00:00:01] Hello\nWorld", interrupted: true)
    try store.save(meeting)
    let id = meeting.id.uuidString.lowercased()
    func library(_ status: Int) -> Library {
        Library(connection: connection) { request in
            #expect(request.url?.absoluteString == "https://library.example.test/base/api/meetings/\(id)")
            #expect(request.httpMethod == "PUT")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-device")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
            #expect(json == ["title": "Plan", "startedAt": "1970-01-01T00:00:00Z", "durationMs": 2345,
                             "source": "ios", "transcript": meeting.transcript, "summary": NSNull()] as NSDictionary)
            return response(request, status: status)
        }
    }
    await #expect(throws: LibraryError.status(503)) { try await library(503).save(meeting) }
    let recovered = try #require(store.load().first)
    #expect(meeting == recovered)
    try await library(204).save(recovered)
    try store.remove(recovered.id)
    #expect(try store.load().isEmpty)
}

@Test func serverOnlyGetsTextAndDeviceAuth() async throws {
    let library = Library(connection: connection) { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-device")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
        switch request.url!.path {
        case "/base/api/realtime-token":
            #expect(request.httpMethod == "POST")
            #expect(body.count == 0)
            return response(request, body: #"{"value":"test-ephemeral","expiresAt":4102444800}"#)
        case "/base/api/summarize":
            #expect(request.httpMethod == "POST")
            #expect(body == ["transcript": "Test"] as NSDictionary)
            return response(request, body: ##"{"summary":"# Notes"}"##)
        default:
            #expect(request.httpMethod == "PUT")
            #expect(body["summary"] as? String == "# Notes")
            return response(request, status: 201)
        }
    }
    let secret = try await library.realtimeToken()
    let request = await OpenAIStream.request(secret: secret)
    #expect(request.url?.absoluteString == "wss://api.openai.com/v1/realtime?intent=transcription")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-ephemeral")
    let summary = try await library.summarize("Test")
    #expect(summary == "# Notes")
    try await library.save(Meeting(title: "Synthetic", transcript: "Test", summary: summary))
}

@Test func invalidTokenSummaryAndRedirectsAreNotSuccess() async {
    let expired = Library(connection: connection) { response($0, body: #"{"value":"expired","expiresAt":1}"#) }
    await #expect(throws: LibraryError.invalidResponse) { try await expired.realtimeToken() }
    let blank = Library(connection: connection) { response($0, body: #"{"summary":" "}"#) }
    await #expect(throws: LibraryError.invalidResponse) { try await blank.summarize("Test") }
    let redirect = Library(connection: connection) { response($0, status: 307) }
    await #expect(throws: LibraryError.status(307)) { try await redirect.save(Meeting(title: "Synthetic")) }
}

@Test func unreadableFileDoesNotHideOtherDrafts() throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let meeting = Meeting(title: "Readable")
    try store.save(meeting)
    let broken = store.directory.appendingPathComponent("other.json")
    try Data("bad".utf8).write(to: broken)
    var warned = false
    let drafts = try store.load { warned = true }
    #expect(drafts == [meeting])
    #expect(warned)
    #expect(FileManager.default.fileExists(atPath: broken.path))
}
