import Foundation

extension Date {
    var meetingLabel: String { formatted(date: .abbreviated, time: .shortened) }
}

struct SpokenTurn {
    let time: String?
    let confirmed: Substring
    let provisional: Substring?

    init(_ line: Substring) {
        var words = line
        if line.first == "[", let end = line.prefix(14).firstIndex(of: "]"),
           line[line.index(after: end)...].first == " ",
           let label = Self.timeLabel(line[line.index(after: line.startIndex)..<end]) {
            time = label
            words = line[end...].dropFirst(2)
        } else {
            time = nil
        }
        if let marker = words.range(of: "[Unconfirmed] "),
           marker.upperBound != words.endIndex,
           marker.lowerBound == words.startIndex || words[..<marker.lowerBound].last?.isWhitespace == true {
            confirmed = words[..<marker.lowerBound]
            provisional = words[marker.upperBound...]
        } else {
            confirmed = words
            provisional = nil
        }
    }

    private static func timeLabel(_ value: Substring) -> String? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts[0].count > 0,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts.dropFirst().allSatisfy({ $0.count == 2 && $0 < "60" }) else { return nil }
        if parts.count == 3 && parts[0] == "00" { return String(value.dropFirst(3)) }
        return String(value)
    }
}

struct Meeting: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var title: String
    var startedAt = Date()
    var durationMs = 0
    var transcript = ""
    var summary: String?
    var interrupted = false
    var interim: String?
    var mayHaveGaps: Bool?
    var syncPending: Bool?

    var annotatedTranscript: String {
        guard let interim, !interim.isEmpty, transcript.hasSuffix(interim) else { return transcript }
        return transcript.dropLast(interim.count) + "[Unconfirmed] " + interim
    }

    var hasText: Bool { !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var saveIssue: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a meeting title before saving." }
        if trimmed.utf16.count > 500 { return "Shorten the meeting title to 500 characters or fewer." }
        if let summary, summary.utf16.count > 200_000 { return "This summary is too long for the library. Share it instead." }
        return nil
    }
    var duration: String { Self.clock(durationMs) }

    static func clock(_ ms: Int) -> String {
        let seconds = ms / 1000
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    struct Upload: Encodable {
        let meeting: Meeting

        enum Keys: CodingKey { case title, startedAt, durationMs, source, transcript, summary }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: Keys.self)
            try fields.encode(meeting.title.trimmingCharacters(in: .whitespacesAndNewlines), forKey: .title)
            try fields.encode(ISO8601DateFormatter().string(from: meeting.startedAt), forKey: .startedAt)
            try fields.encode(meeting.durationMs, forKey: .durationMs)
            try fields.encode("ios", forKey: .source)
            try fields.encode(meeting.annotatedTranscript, forKey: .transcript)
            try fields.encode(meeting.summary, forKey: .summary)
        }
    }
}

struct DraftRow: Identifiable, Decodable, Sendable {
    let id: UUID
    let title: String
    let startedAt: Date
    let durationMs: Int
    let interrupted: Bool
    let syncPending: Bool?

    init(_ meeting: Meeting) {
        id = meeting.id
        title = meeting.title
        startedAt = meeting.startedAt
        durationMs = meeting.durationMs
        interrupted = meeting.interrupted
        syncPending = meeting.syncPending
    }
}

struct DraftIndex: Sendable {
    var rows = [DraftRow]()
    var unreadable = false
}

struct DraftStore: Sendable {
    let directory: URL

    private func path(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }

    private func files() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    func index(query: String = "") async throws -> DraftIndex {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let decoder = JSONDecoder()
        var index = DraftIndex()
        for file in try files() {
            try Task.checkCancellation()
            do {
                let data = try Data(contentsOf: file)
                let row: DraftRow
                if search.isEmpty {
                    row = try decoder.decode(DraftRow.self, from: data)
                } else {
                    let meeting = try decoder.decode(Meeting.self, from: data)
                    guard meeting.title.localizedStandardContains(search)
                            || meeting.summary?.localizedStandardContains(search) == true
                            || meeting.transcript.localizedStandardContains(search) else { continue }
                    row = DraftRow(meeting)
                }
                guard file.lastPathComponent == path(row.id).lastPathComponent else {
                    index.unreadable = true
                    continue
                }
                index.rows.append(row)
            } catch {
                index.unreadable = true
            }
        }
        index.rows.sort { $0.startedAt > $1.startedAt }
        return index
    }

    func open(_ id: UUID) async throws -> Meeting {
        let meeting = try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: path(id)))
        guard meeting.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return meeting
    }

    func load(onUnreadable: () -> Void = {}) throws -> [Meeting] {
        try files()
            .compactMap { file -> Meeting? in
                guard let meeting = try? JSONDecoder().decode(Meeting.self, from: Data(contentsOf: file)) else {
                    onUnreadable()
                    return nil
                }
                return meeting
            }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func save(_ meeting: Meeting) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(meeting).write(to: path(meeting.id), options: options)
    }

    func remove(_ id: UUID) throws {
        let file = path(id)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }
}
