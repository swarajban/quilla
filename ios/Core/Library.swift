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
              !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        self.base = url
        self.token = token
    }
}

enum LibraryError: Error, Equatable {
    case status(Int), invalidResponse

    static func hint(for error: Error) -> String {
        switch error {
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
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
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

    func realtimeToken() async throws -> String {
        struct Secret: Decodable { let value: String; let expiresAt: Int }
        let data = try await request("realtime-token", body: [String: String]())
        guard let secret = try? JSONDecoder().decode(Secret.self, from: data),
              !secret.value.isEmpty, secret.value.utf8.allSatisfy({ (33...126).contains($0) }),
              Double(secret.expiresAt) > Date().timeIntervalSince1970 else { throw LibraryError.invalidResponse }
        return secret.value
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
        _ = try await request("meetings/" + meeting.id.uuidString.lowercased(),
                              body: Meeting.Upload(meeting: meeting), method: "PUT")
    }
}
