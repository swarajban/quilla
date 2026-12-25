import Foundation

/// Small optional files beside a recording. They are additive: meta.json,
/// transcripts and summaries are never rewritten to hold what lives here.
enum MeetingSidecar {
    /// The user's own overrides: `{"title": String, "pinned": Bool}`.
    static let user = "user.json"
    /// Calendar context: read here only for its top-level `title`.
    static let context = "context.json"
    /// AI-derived insights: read here only for its top-level `title`.
    static let insights = "insights.json"

    /// The top-level JSON object of a regular, reasonably small sidecar file.
    /// Missing, oversized, symlinked or malformed files read as nil.
    static func object(_ file: String, in dir: URL, limit: Int = 1 << 20) -> [String: Any]? {
        guard let data = data(file, in: dir, limit: limit) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The bytes of a regular file in a meeting folder, or nil when it is
    /// missing, a symlink, or larger than `limit`. One `lstat` decides, which
    /// keeps listing thousands of folders that have no sidecars cheap.
    static func data(_ file: String, in dir: URL, limit: Int = .max) -> Data? {
        let path = dir.path + "/" + file
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) <= limit else { return nil }
        return FileManager.default.contents(atPath: path)
    }

    /// True only when nothing at all has that name in the folder.
    static func missing(_ file: String, in dir: URL) -> Bool {
        var info = stat()
        return lstat(dir.path + "/" + file, &info) != 0 && errno == ENOENT
    }

    static func isFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}

/// What the user changed about one meeting, stored in `user.json`.
struct MeetingUserData: Equatable, Sendable {
    var title: String?
    var pinned = false

    init(title: String? = nil, pinned: Bool = false) {
        self.title = title.flatMap(MeetingTitle.clean)
        self.pinned = pinned
    }

    static func read(in dir: URL) -> Self {
        guard let json = MeetingSidecar.object(MeetingSidecar.user, in: dir) else { return Self() }
        return Self(title: json["title"] as? String, pinned: json["pinned"] as? Bool == true)
    }

    /// Apply a change the user asked for. Keys this build does not know are
    /// kept, the write is atomic, and a file with nothing left in it is
    /// removed so an untouched meeting folder stays exactly as recorded.
    @discardableResult
    static func update(in dir: URL, _ change: (inout Self) -> Void) throws -> Self {
        var json = MeetingSidecar.object(MeetingSidecar.user, in: dir) ?? [:]
        var value = Self(title: json["title"] as? String, pinned: json["pinned"] as? Bool == true)
        let before = value
        change(&value)
        value.title = value.title.flatMap(MeetingTitle.clean)
        guard value != before else { return value }
        if let title = value.title { json["title"] = title } else { json.removeValue(forKey: "title") }
        if value.pinned { json["pinned"] = true } else { json.removeValue(forKey: "pinned") }
        let url = dir.appendingPathComponent(MeetingSidecar.user)
        if json.isEmpty {
            if (try? url.checkResourceIsReachable()) == true { try FileManager.default.removeItem(at: url) }
        } else {
            try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
                .write(to: url, options: .atomic)
        }
        return value
    }
}

/// The one place a meeting's displayed title is decided. Precedence: the
/// user's rename, then the calendar event, then the AI title, then the name
/// in the folder, then the time it started.
enum MeetingTitle {
    enum Source: String, Sendable { case user, calendar, insights, folder, time }

    struct Resolved: Equatable, Sendable {
        let text: String
        let source: Source
    }

    static let limit = 200

    /// One trimmed line of at most `limit` characters, or nil when nothing is left.
    static func clean(_ raw: String) -> String? {
        let line = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.prefix(limit))
    }

    /// The title a sidecar file supplies, if any, without the folder fallback.
    static func sidecar(in dir: URL) -> Resolved? {
        let sources: [(String, Source)] = [(MeetingSidecar.user, .user), (MeetingSidecar.context, .calendar),
                                           (MeetingSidecar.insights, .insights)]
        for (file, source) in sources {
            if let title = (MeetingSidecar.object(file, in: dir)?["title"] as? String).flatMap(clean) {
                return Resolved(text: title, source: source)
            }
        }
        return nil
    }

    /// The title from the recording's folder name or, failing that, its start time.
    static func fallback(folder: String, started: Date) -> Resolved {
        guard let name = RecordingSession.name(from: folder) else {
            return Resolved(text: "Meeting at \(started.formatted(date: .omitted, time: .shortened))", source: .time)
        }
        return Resolved(text: name.prefix(1).uppercased() + name.dropFirst(), source: .folder)
    }

    static func resolve(in dir: URL, started: Date) -> Resolved {
        sidecar(in: dir) ?? fallback(folder: dir.lastPathComponent, started: started)
    }
}
