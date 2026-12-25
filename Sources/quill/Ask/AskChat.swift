import Foundation

/// A saved Ask conversation. For one meeting this is chat.json in its
/// folder; the library-wide conversation is one local file outside every
/// meeting. Property names are the JSON schema.
struct AskChat: Codable, Equatable, Sendable {
    struct Citation: Codable, Equatable, Sendable {
        var meeting: Int?
        var turn: Int
        var start_ms: Int

        var ref: AskRef { AskRef(meeting: meeting ?? 0, turn: turn) }
    }

    /// A meeting a library answer drew on, with the title it had then.
    struct Source: Codable, Equatable, Sendable {
        var number: Int
        var folder: String
        var title: String
    }

    struct Exchange: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        /// Whole seconds, so a saved conversation reads back equal.
        var at = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        var question: String
        var answer = ""
        var provider: String?
        var model: String?
        var citations = [Citation]()
        var sources: [Source]?
        var stopped = false
        var truncated = false
        /// Set when only part of a long transcript was sent: [sent, total] turns.
        var partial: [Int]?

        init(question: String) { self.question = question }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            at = try values.decodeIfPresent(Date.self, forKey: .at) ?? Date(timeIntervalSince1970: 0)
            question = try values.decode(String.self, forKey: .question)
            answer = try values.decodeIfPresent(String.self, forKey: .answer) ?? ""
            provider = try values.decodeIfPresent(String.self, forKey: .provider)
            model = try values.decodeIfPresent(String.self, forKey: .model)
            citations = try values.decodeIfPresent([Citation].self, forKey: .citations) ?? []
            sources = try values.decodeIfPresent([Source].self, forKey: .sources)
            stopped = try values.decodeIfPresent(Bool.self, forKey: .stopped) ?? false
            truncated = try values.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
            partial = try values.decodeIfPresent([Int].self, forKey: .partial)
        }

        var refs: [AskRef: Int] { Dictionary(citations.map { ($0.ref, $0.start_ms) }) { first, _ in first } }
    }

    var version = 1
    /// The provider the user allowed for a meeting recorded before Quilla
    /// pinned a text policy. Meaningless for any other meeting.
    var consent: String?
    /// Library only: also search meetings recorded before policies were pinned.
    var include_older: Bool?
    /// Library only: folder names in the order they were first sent; a
    /// meeting's number (M1, M2, ...) is its position here plus one.
    var meetings: [String]?
    var exchanges = [Exchange]()

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        consent = try values.decodeIfPresent(String.self, forKey: .consent)
        include_older = try values.decodeIfPresent(Bool.self, forKey: .include_older)
        meetings = try values.decodeIfPresent([String].self, forKey: .meetings)
        exchanges = try values.decodeIfPresent([Exchange].self, forKey: .exchanges) ?? []
    }

    /// Nothing worth a file: no conversation and no choice the user made.
    var isBlank: Bool { exchanges.isEmpty && consent == nil && include_older != true }

    var history: [AskExchange] { exchanges.map { AskExchange(question: $0.question, answer: $0.answer) } }
}

struct AskStore: Equatable, Sendable {
    static let limit = 200
    let url: URL
    /// Outside a meeting folder the file is the user's alone.
    var privately = false

    static func meeting(_ dir: URL) -> AskStore { AskStore(url: dir.appendingPathComponent("chat.json")) }

    func read() -> AskChat {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = AskFile.data(url.lastPathComponent, in: url.deletingLastPathComponent()),
              let chat = try? decoder.decode(AskChat.self, from: data), chat.version == 1 else { return AskChat() }
        return chat
    }

    /// Atomic. A blank conversation removes the file, so clearing leaves the
    /// folder as it was before the first question.
    func write(_ chat: AskChat) throws {
        let manager = FileManager.default
        guard !chat.isBlank else {
            if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
            return
        }
        var saved = chat
        saved.exchanges = Array(chat.exchanges.suffix(Self.limit))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(saved)
        if privately {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        try data.write(to: url, options: .atomic)
        if privately { try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
    }
}
