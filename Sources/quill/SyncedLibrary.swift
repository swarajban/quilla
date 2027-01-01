import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SyncedEntry: Decodable, Identifiable, Sendable {
    enum Source: String, Decodable, Sendable { case mac, ios }
    let id: UUID
    let title: String
    let startedAt: Date
    let durationMs: Int
    let source: Source
    let excerpt: String?
}

struct SyncedMeeting: Decodable, Sendable {
    let id: UUID
    let title: String
    let summary: String?
    let transcript: String
}

struct LibraryReader: Sendable {
    struct Page: Decodable {
        let meetings: [SyncedEntry]
        let nextOffset: Int?
    }

    enum Failure: Error, Equatable {
        case setup, changed, status(Int), invalid

        func message(detail: Bool) -> String {
            switch self {
            case .setup: "Add an HTTPS library URL and this Mac’s device token in Settings → Library Sync. Sync new meetings can stay off."
            case .changed: "Library settings changed. Close this window and reopen Synced meetings."
            case .status(400): "Try a shorter search (up to 200 characters)."
            case .status(401): "Check this Mac’s device token in Settings → Library Sync."
            case .status(403): "This Mac’s token can upload but can’t read meetings. Browsing needs a read-enabled device token."
            case .status(404) where detail: "This meeting is no longer available. Refresh the list."
            case .status(429), .status(503): "The library is busy. Try again in a moment."
            case .status(500...599): "The library is unavailable. Try again later."
            default: "Check the library URL and make sure the server supports browsing."
            }
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
    }()

    var configuration: @Sendable () -> LibraryConnection? = {
        guard !EngineAccess.browseOnly, let json = Config.current().json else { return nil }
        return Config.libraryConnection(json: json, environment: ProcessInfo.processInfo.environment, store: MacKeychain())
    }
    var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await session.data(for: $0) }

    func list(_ connection: LibraryConnection, query: String, offset: Int) async throws -> Page {
        struct Search: Encodable {
            let query: String
            let offset: Int
            let limit = 25
        }
        let search = Search(query: query, offset: offset)
        guard query.utf16.count <= 200 else { throw Failure.status(400) }
        let page: Page = try await post(connection, "list", search)
        guard page.meetings.count <= search.limit, page.meetings.allSatisfy({ $0.durationMs >= 0 }),
              page.nextOffset.map({ $0 > offset && !page.meetings.isEmpty }) ?? true else { throw Failure.invalid }
        return page
    }

    func read(_ connection: LibraryConnection, id: UUID) async throws -> SyncedMeeting {
        let meeting: SyncedMeeting = try await post(connection, "read", ["id": id.uuidString.lowercased()])
        guard meeting.id == id else { throw Failure.invalid }
        return meeting
    }

    private func post<T: Decodable>(_ connection: LibraryConnection, _ path: String, _ body: some Encodable) async throws -> T {
        guard configuration() == connection else { throw Failure.changed }
        let url = connection.baseURL.appendingPathComponent("api/\(path)")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        try Task.checkCancellation()
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        guard configuration() == connection else { throw Failure.changed }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.invalid }
        guard http.statusCode == 200 else { throw Failure.status(http.statusCode) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { value in
            let text = try value.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            return try Date(text, strategy: .iso8601)
        }
        guard let result = try? decoder.decode(T.self, from: data) else { throw Failure.invalid }
        return result
    }
}

@MainActor @Observable
final class SyncedLibrary: Identifiable {
    private let reader: LibraryReader
    private let connection: LibraryConnection?
    @ObservationIgnored private var request: Task<Void, Never>?
    var host: String? { connection?.baseURL.host }
    private(set) var query = ""
    private(set) var entries: [SyncedEntry] = []
    private(set) var nextOffset: Int?
    private(set) var selected: UUID?
    private(set) var meeting: SyncedMeeting?
    private(set) var loading = false
    private(set) var error: String?

    init(reader: LibraryReader = LibraryReader()) {
        self.reader = reader
        connection = reader.configuration()
    }

    func close() {
        request?.cancel()
        request = nil
        query = ""
        entries = []
        nextOffset = nil
        selected = nil
        meeting = nil
        error = nil
        loading = false
    }

    @discardableResult
    func load(_ search: String = "", more: Bool = false) -> Task<Void, Never> {
        let offset = more ? nextOffset ?? 0 : 0
        if !more {
            close()
            query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return run { [reader, query] connection in
            let page = try await reader.list(connection, query: query, offset: offset)
            try Task.checkCancellation()
            var seen = Set(self.entries.map(\.id))
            self.entries.append(contentsOf: page.meetings.filter { seen.insert($0.id).inserted })
            self.nextOffset = page.nextOffset
        }
    }

    @discardableResult
    func open(_ id: UUID) -> Task<Void, Never> {
        selected = id
        meeting = nil
        return run { [reader] connection in
            let meeting = try await reader.read(connection, id: id)
            try Task.checkCancellation()
            self.meeting = meeting
        }
    }

    private func run(_ operation: @escaping @MainActor (LibraryConnection) async throws -> Void) -> Task<Void, Never> {
        request?.cancel()
        loading = true
        error = nil
        let task = Task {
            defer { if !Task.isCancelled { loading = false } }
            do {
                guard let connection else { throw LibraryReader.Failure.setup }
                try await operation(connection)
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? LibraryReader.Failure
                let message = failure?.message(detail: selected != nil) ?? "Check your connection and try again."
                if failure == .changed || failure == .status(401) || failure == .status(403) { close() }
                self.error = message
            }
        }
        request = task
        return task
    }
}
