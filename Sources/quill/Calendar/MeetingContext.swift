import Foundation

struct MeetingContext: Encodable, Equatable, Sendable {
    let title: String?
    let participants: [String]
    var summaryConsent: UUID?

    init(title: String?, participants: [String]) {
        self.title = Self.line(title, limit: MeetingTitle.limit)
        var names = [String]()
        var seen = Set<String>()
        for raw in participants {
            guard let name = Self.line(raw, limit: 80, rejectAddress: true),
                  seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
            if names.count == 100 { break }
        }
        self.participants = names
    }

    private static func isAddress(_ raw: some StringProtocol) -> Bool {
        let text = raw.lowercased()
        return text.contains("@") || text.contains("://") || text.contains("www.") ||
            text.contains("meet.google.com/") || text.contains("zoom.us/") || text.contains("zoom.com/") ||
            text.contains("teams.microsoft.com/") || text.contains("teams.live.com/") || text.contains("teams.cloud.microsoft/")
    }

    private static func line(_ raw: String?, limit: Int, rejectAddress: Bool = false) -> String? {
        guard let raw else { return nil }
        let clean = String(raw.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format: scalar.properties.isWhitespace
            default: true
            }
        })
        let words = clean.split(whereSeparator: \.isWhitespace)
        let safe = words.filter { !isAddress($0) }
        guard !rejectAddress || safe.count == words.count else { return nil }
        let value = safe.joined(separator: " ")
        let bounded = value.prefix(limit)
        return bounded.isEmpty || bounded.utf8.count > limit * 8 ? nil : String(bounded)
    }

    static func read(in dir: URL) -> Self? {
        guard let json = MeetingSidecar.object(MeetingSidecar.context, in: dir, limit: 1_000_000) else { return nil }
        var context = Self(title: json["title"] as? String, participants: json["participants"] as? [String] ?? [])
        context.summaryConsent = (json["summaryConsent"] as? String).flatMap(UUID.init(uuidString:))
        return context.title == nil && context.participants.isEmpty ? nil : context
    }

    func create(in dir: URL) throws {
        let data = try JSONEncoder().encode(self)
        let temp = dir.appendingPathComponent(".context-\(UUID().uuidString)")
        let fm = FileManager.default
        try data.write(to: temp, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: temp) }
        try fm.moveItem(at: temp, to: dir.appendingPathComponent(MeetingSidecar.context))
    }
}
