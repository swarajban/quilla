import Foundation

struct MeetingContext: Encodable, Equatable, Sendable {
    let title: String?
    let participants: [String]

    init(title: String?, participants: [String]) {
        self.title = Self.line(title, limit: MeetingTitle.limit)
        var names = [String]()
        var seen = Set<String>()
        for raw in participants {
            guard let name = Self.line(raw, limit: 80), !name.contains("@"),
                  !name.contains("://"), seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
            if names.count == 100 { break }
        }
        self.participants = names
    }

    private static func line(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let value = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        let bounded = value.prefix(limit)
        return bounded.isEmpty || bounded.utf8.count > limit * 8 ? nil : String(bounded)
    }

    static func read(in dir: URL) -> Self? {
        guard let json = MeetingSidecar.object(MeetingSidecar.context, in: dir, limit: 1_000_000) else { return nil }
        let context = Self(title: json["title"] as? String, participants: json["participants"] as? [String] ?? [])
        return context.title == nil && context.participants.isEmpty ? nil : context
    }

    func create(in dir: URL) throws {
        let data = try JSONEncoder().encode(self)
        let temp = dir.appendingPathComponent(".context-\(UUID().uuidString)")
        let fm = FileManager.default
        try data.write(to: temp, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: temp) }
        try fm.linkItem(at: temp, to: dir.appendingPathComponent(MeetingSidecar.context))
    }
}
