import Foundation

/// Small optional files beside a recording. They are additive: meta.json,
/// transcripts and summaries are never rewritten to hold what lives here.
enum MeetingSidecar {
    /// The user's own overrides: `{"title": String, "pinned": Bool, "done": [String]}`.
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
    /// Something is at `user.json` that is not a readable JSON object. It is left exactly as found.
    struct Damaged: Error {}

    var title: String?
    var pinned = false
    /// Action items the user ticked off, by `ActionItem.key`.
    var done: Set<String> = []

    init(title: String? = nil, pinned: Bool = false, done: Set<String> = []) {
        self.title = title.flatMap(MeetingTitle.clean)
        self.pinned = pinned
        self.done = done
    }

    private init(_ json: [String: Any]) {
        self.init(title: json["title"] as? String, pinned: json["pinned"] as? Bool == true,
                  done: Set((json["done"] as? [Any] ?? []).compactMap { $0 as? String }))
    }

    static func read(in dir: URL) -> Self {
        MeetingSidecar.object(MeetingSidecar.user, in: dir).map(Self.init) ?? Self()
    }

    /// Apply a change the user asked for. Keys this build does not know are
    /// kept, the write is atomic, and a file with nothing left in it is
    /// removed so an untouched meeting folder stays exactly as recorded.
    /// A file that exists but cannot be read as a JSON object (truncated,
    /// oversized, a link, not an object) is never replaced: this throws.
    @discardableResult
    static func update(in dir: URL, _ change: (inout Self) -> Void) throws -> Self {
        let found = MeetingSidecar.object(MeetingSidecar.user, in: dir)
        guard found != nil || MeetingSidecar.missing(MeetingSidecar.user, in: dir) else { throw Damaged() }
        var json = found ?? [:]
        var value = Self(json)
        let before = value
        change(&value)
        value.title = value.title.flatMap(MeetingTitle.clean)
        guard value != before else { return value }
        if let title = value.title { json["title"] = title } else { json.removeValue(forKey: "title") }
        if value.pinned { json["pinned"] = true } else { json.removeValue(forKey: "pinned") }
        if value.done.isEmpty { json.removeValue(forKey: "done") } else { json["done"] = value.done.sorted() }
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
/// user's rename, then the name typed when the recording was started (kept
/// in the folder name), then the calendar event, then the AI title, then
/// the time it started. A name a person typed is never replaced by a
/// calendar or AI title.
enum MeetingTitle {
    enum Source: String, Sendable { case user, calendar, insights, folder, time }

    struct Resolved: Equatable, Sendable {
        let text: String
        let source: Source
    }

    static let limit = 200

    /// One trimmed line of at most `limit` characters, or nil when nothing is
    /// left. Control and invisible formatting characters are dropped (a title
    /// can come from a model reading untrusted speech); joiners that shape
    /// emoji and scripts are kept.
    static func clean(_ raw: String) -> String? {
        cleanLine(raw).map { String($0.prefix(limit)) }
    }

    static func cleanLine(_ raw: String) -> String? {
        var line = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: line.append(" ")
            case .format where scalar != "\u{200C}" && scalar != "\u{200D}": continue
            default: line.append(scalar)
            }
        }
        let words = String(line).split(separator: " ", omittingEmptySubsequences: true)
        let text = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// A title that outranks the one recorded with the meeting, if any: the
    /// user's rename always, a calendar or AI title only when no name was
    /// typed at the start. Pass `user` when user.json has already been read,
    /// so it is not read twice.
    static func sidecar(in dir: URL, user: MeetingUserData? = nil, includeCalendar: Bool = true) -> Resolved? {
        if let title = user.map(\.title) ?? (MeetingSidecar.object(MeetingSidecar.user, in: dir)?["title"] as? String).flatMap(clean) {
            return Resolved(text: title, source: .user)
        }
        guard RecordingSession.name(from: dir.lastPathComponent) == nil else { return nil }
        for (file, source) in [(MeetingSidecar.context, Source.calendar), (MeetingSidecar.insights, .insights)] {
            if source == .calendar && !includeCalendar { continue }
            if let title = (MeetingSidecar.object(file, in: dir)?["title"] as? String).flatMap(clean) {
                return Resolved(text: title, source: source)
            }
        }
        return nil
    }

    /// The name typed at the start, as the folder keeps it, or failing that the start time.
    static func fallback(folder: String, started: Date) -> Resolved {
        guard let name = RecordingSession.name(from: folder) else {
            return Resolved(text: "Meeting at \(started.formatted(date: .omitted, time: .shortened))", source: .time)
        }
        return Resolved(text: name.prefix(1).uppercased() + name.dropFirst(), source: .folder)
    }

    static func resolve(in dir: URL, started: Date, user: MeetingUserData? = nil) -> Resolved {
        sidecar(in: dir, user: user) ?? fallback(folder: dir.lastPathComponent, started: started)
    }

    static func forSync(in dir: URL, started: Date) -> Resolved {
        sidecar(in: dir, includeCalendar: false) ?? fallback(folder: dir.lastPathComponent, started: started)
    }
}
