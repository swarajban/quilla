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
    #expect(Connection(server: "https://example.test", token: "xai-synthetic") == nil)
    #expect(XAIKey("test-device", deviceToken: connection.token) == nil)
    #expect(XAIKey("abc\r\nHeader: invalid", deviceToken: nil) == nil)
    #expect(XAIKey("  ", deviceToken: nil) == nil)
}

@Test func stableRetryAfterRelaunch() async throws {
    let store = DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let meeting = Meeting(title: "Plan", startedAt: Date(timeIntervalSince1970: 0),
                          durationMs: 2345, transcript: "[00:00:01] Hello\nWorld", interrupted: true, syncPending: true)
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
    #expect(recovered.syncPending == true)
    try await library(204).save(recovered)
    try store.remove(recovered.id)
    #expect(try store.load().isEmpty)
}

@Test func loadsOlderDraftsWithoutInterimOrRetryMetadata() throws {
    let json = #"{"title":"Older","id":"9ed2ecfa-11fd-4bcd-9158-181dc03ed347","startedAt":0,"durationMs":1000,"interrupted":true,"transcript":"Earlier words"}"#
    let draft = try JSONDecoder().decode(Meeting.self, from: Data(json.utf8))
    #expect(draft.annotatedTranscript == "Earlier words" && draft.interrupted)
    #expect(draft.interim == nil && draft.mayHaveGaps == nil && draft.syncPending == nil)
}

@Test func serverOnlyGetsTextAndDeviceAuth() async throws {
    let key = try #require(XAIKey("xai-synthetic", deviceToken: connection.token))
    let request = await XAIStream.request(key: key)
    #expect(request.url?.absoluteString == "wss://api.grok.com/v1/stt?model=grok-voice-transcribe-2.0&sample_rate=24000&encoding=pcm&interim_results=true")
    #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer xai-synthetic"])
    let library = Library(connection: connection) { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-device")
        #expect(request.url?.host == "library.example.test")
        #expect(!String(decoding: request.httpBody!, as: UTF8.self).contains(key.value))
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
        switch request.url!.path {
        case "/base/api/summarize":
            #expect(request.httpMethod == "POST")
            #expect(body == ["transcript": "Test"] as NSDictionary)
            return response(request, body: ##"{"summary":"# Notes"}"##)
        case let path where path.hasPrefix("/base/api/meetings/"):
            #expect(request.httpMethod == "PUT")
            #expect(body["summary"] as? String == "# Notes")
            return response(request, status: 201)
        default:
            Issue.record("Only summary and sync may contact the library")
            return response(request, status: 404)
        }
    }
    let summary = try await library.summarize("Test")
    #expect(summary == "# Notes")
    try await library.save(Meeting(title: "Synthetic", transcript: "Test", summary: summary))
}

@Test func invalidTokenSummaryAndRedirectsAreNotSuccess() async {
    let expired = Library(connection: connection) { response($0, status: 401) }
    await #expect(throws: LibraryError.status(401)) { try await expired.save(Meeting(title: "Synthetic")) }
    let blank = Library(connection: connection) { response($0, body: #"{"summary":" "}"#) }
    await #expect(throws: LibraryError.invalidResponse) { try await blank.summarize("Test") }
    let redirect = Library(connection: connection) { response($0, status: 307) }
    await #expect(throws: LibraryError.status(307)) { try await redirect.save(Meeting(title: "Synthetic")) }
}

#if !canImport(FoundationNetworking)
@Test func rejectsWebSocketRedirectsWithoutContactingEitherHost() async throws {
    let key = try #require(XAIKey("xai-synthetic", deviceToken: connection.token))
    let request = await XAIStream.request(key: key)
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.webSocketTask(with: request)
    let response = try #require(HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil,
                                               headerFields: ["Location": "https://library.example.test/"]))
    let result: URLRequest? = await withCheckedContinuation { continuation in
        NoRedirects().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                 newRequest: URLRequest(url: connection.base)) { continuation.resume(returning: $0) }
    }
    #expect(result == nil)
}
#endif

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
