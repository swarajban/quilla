import Foundation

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

struct DraftStore {
    let directory: URL

    private func path(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }

    func load(onUnreadable: () -> Void = {}) throws -> [Meeting] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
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
