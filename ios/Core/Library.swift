import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct Connection: Codable, Sendable {
    let base: URL
    let token: String

    init?(server: String, token: String) {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: server), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              !token.isEmpty, !token.lowercased().hasPrefix("xai-"),
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        self.base = url
        self.token = token
    }
}

enum LibraryError: Error, Equatable {
    case status(Int), invalidResponse

    static func hint(for error: Error) -> String {
        switch error {
        case LibraryError.status(400): "The library rejected this text. Check the title and meeting size."
        case LibraryError.status(413): "This text is too large for the library."
        case LibraryError.status(429): "Too many requests. Wait a moment before trying again."
        case LibraryError.status(401), LibraryError.status(403): "Check the device token in Settings."
        case LibraryError.status(404): "Check the server URL in Settings."
        case LibraryError.status(503): "The service isn’t configured or is unavailable."
        case LibraryError.status(let code): "The server returned HTTP \(code). Try again."
        case LibraryError.invalidResponse: "Check the server configuration and device clock."
        default: "Check your connection and try again."
        }
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Library: Sendable {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()
    let connection: Connection
    var transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
        try await session.data(for: $0)
    }

    private func request(_ path: String, body: some Encodable, method: String = "POST") async throws -> Data {
        var request = URLRequest(url: connection.base.appendingPathComponent("api/" + path))
        request.httpMethod = method
        request.setValue("Bearer " + connection.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = path == "summarize" ? 90 : 20
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw LibraryError.invalidResponse }
        guard (200...299).contains(http.statusCode) else { throw LibraryError.status(http.statusCode) }
        return data
    }

    func summarize(_ transcript: String) async throws -> String {
        struct Result: Decodable { let summary: String }
        let data = try await request("summarize", body: ["transcript": transcript])
        guard let result = try? JSONDecoder().decode(Result.self, from: data),
              !result.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LibraryError.invalidResponse
        }
        return result.summary
    }

    func save(_ meeting: Meeting) async throws {
        guard meeting.saveIssue == nil else { throw LibraryError.status(400) }
        _ = try await request("meetings/" + meeting.id.uuidString.lowercased(),
                              body: Meeting.Upload(meeting: meeting), method: "PUT")
    }

    func list(_ search: LibrarySearch, offset: Int = 0) async throws -> LibraryPage {
        struct Request: Encodable {
            let query: String
            let source: LibrarySource?
            let offset: Int
            let limit = 25
        }
        let body = Request(query: search.query, source: search.source, offset: offset)
        guard body.query.utf16.count <= 200 else { throw LibraryError.status(400) }
        let data = try await request("list", body: body)
        guard let page = try? Self.decoder().decode(LibraryPage.self, from: data),
              page.meetings.count <= body.limit,
              page.meetings.allSatisfy({ $0.durationMs >= 0 }),
              page.nextOffset.map({ $0 > offset && !page.meetings.isEmpty }) ?? true else {
            throw LibraryError.invalidResponse
        }
        return page
    }

    func read(_ id: UUID) async throws -> SavedMeeting {
        let data = try await request("read", body: ["id": id.uuidString.lowercased()])
        guard let meeting = try? Self.decoder().decode(SavedMeeting.self, from: data),
              meeting.entry.id == id, meeting.entry.durationMs >= 0 else {
            throw LibraryError.invalidResponse
        }
        return meeting
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            return try Date(value, strategy: .iso8601)
        }
        return decoder
    }
}
