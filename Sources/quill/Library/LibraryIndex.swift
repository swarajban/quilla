import Foundation
import SQLite3

/// A full-text index of the meeting library, so search answers as you type
/// instead of decoding every transcript again.
///
/// It is a cache: one SQLite file kept outside the recordings folder, built
/// only by reading meetings, and safe to delete at any time. Nothing in a
/// meeting folder is ever written. A meeting is indexed again when the size
/// or modification time of one of its documents changes.
actor LibraryIndex {
    static let schema: Int32 = 2
    private static let span = Int64(LibraryPassage.Kind.span)
    private static let documents = ["meta.json", "transcript.json", "summary.md", "summary.json", "notes.md",
                                    MeetingSidecar.user, MeetingSidecar.context, MeetingSidecar.insights]

    private let database: Database
    private let reader: Reader
    /// Whether the index held any meeting when it was opened or last written.
    private(set) var populated: Bool

    /// Where the index for one recordings folder lives: the user's caches
    /// folder, never the recordings folder itself.
    static func location(for root: URL) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in root.standardizedFileURL.path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return caches.appendingPathComponent("com.swarajban.quill/library-index", isDirectory: true)
            .appendingPathComponent(String(hash, radix: 16) + ".sqlite")
    }

    /// Open or create the index. Nil when it cannot be used (no caches
    /// folder, no FTS5, unwritable disk); the library then searches the slow way.
    init?(at url: URL?) {
        guard let url else { return nil }
        func open() throws -> (Database, Reader, Bool) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let database = try Database(path: url.path)
            try database.run("PRAGMA journal_mode = WAL")
            try database.run("PRAGMA synchronous = NORMAL")
            // What is removed from the index is overwritten, not merely unlinked: a trashed meeting's
            // words should not linger in a cache file.
            try database.run("PRAGMA secure_delete = ON")
            let version = try database.scalar("PRAGMA user_version")
            if version != Int64(Self.schema) {
                try database.run("DROP TABLE IF EXISTS meeting")
                try database.run("DROP TABLE IF EXISTS passage")
                try database.run("""
                    CREATE TABLE meeting(id INTEGER PRIMARY KEY, folder TEXT NOT NULL UNIQUE, stamp TEXT NOT NULL,
                        preview TEXT NOT NULL, actions TEXT NOT NULL)
                    """)
                try database.run("""
                    CREATE VIRTUAL TABLE passage USING fts5(text, segment UNINDEXED, start_ms UNINDEXED,
                        tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3')
                    """)
                try database.run("PRAGMA user_version = \(Self.schema)")
            }
            try? database.run("INSERT INTO passage(passage, rank) VALUES('secure-delete', 1)")
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let meetings = try database.scalar("SELECT count(*) FROM meeting")
            return (database, Reader(try Database(path: url.path, readOnly: true)), meetings > 0)
        }
        Self.prune(beside: url)
        do {
            (database, reader, populated) = try open()
        } catch {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
            guard let fresh = try? open() else { return nil }
            (database, reader, populated) = fresh
        }
    }

    /// Remove other cache databases that have not changed for a month.
    private static func prune(beside url: URL, olderThan age: TimeInterval = 30 * 86_400) {
        let keep = url.lastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent != keep && file.pathExtension == "sqlite" {
            let stem = file.deletingPathExtension().lastPathComponent
            guard (1...16).contains(stem.count), stem.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let changed = values.contentModificationDate, changed.timeIntervalSinceNow < -age,
                  !FileManager.default.fileExists(atPath: file.path + "-wal"),
                  !FileManager.default.fileExists(atPath: file.path + "-shm") else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Forget everything, so the next `sync` reads every meeting again. For when the user asks to rebuild.
    func reset() throws {
        try database.run("BEGIN IMMEDIATE")
        do {
            try database.run("DELETE FROM meeting")
            try database.run("DELETE FROM passage")
            try database.run("COMMIT")
        } catch {
            try? database.run("ROLLBACK")
            throw error
        }
        try? database.run("PRAGMA wal_checkpoint(TRUNCATE)")
        populated = false
    }

    // MARK: - Keeping up with the folder

    struct Entry: Sendable {
        let folder: String
        let stamp: String
        let preview: String
        let actions: [ActionItem]
        let passages: [LibraryPassage]
    }

    /// Bring the index in line with `meetings`, reading only meetings whose
    /// documents changed. With `only`, check just those folders and leave the
    /// rest as they are. Returns whether anything in the index changed.
    @discardableResult
    nonisolated func sync(_ meetings: [LocalMeeting], only: Set<String>? = nil) async throws -> Bool {
        var known = try await stamps()
        var changed = false
        var batch = [Entry]()
        for meeting in meetings {
            let folder = meeting.id.lastPathComponent
            if let only, !only.contains(folder) { continue }
            try Task.checkCancellation()
            let (stamp, local) = Self.stamp(meeting)
            if known.removeValue(forKey: folder) == stamp { continue }
            var document = LocalMeeting.Document()
            var notes: String?
            if local {
                document = await LocalMeeting.document(meeting.id)
                notes = Self.notes(in: meeting.id)
            }
            batch.append(Entry(folder: folder, stamp: stamp, preview: LibraryPassage.preview(document.summary),
                               actions: local ? ActionItem.read(in: meeting.id, summary: document.summary) : [],
                               passages: LibraryPassage.passages(title: meeting.title, started: meeting.started,
                                                                 folder: folder, document: document, notes: notes)))
            if batch.count == 20 {
                try await write(batch)
                batch.removeAll(keepingCapacity: true)
                changed = true
            }
        }
        let gone = only == nil ? Array(known.keys) : []
        if !batch.isEmpty || !gone.isEmpty {
            try await write(batch, removing: gone)
            changed = true
        }
        return changed
    }

    /// Size and modification time of each document, plus what the list shows.
    /// `local` is false when a document is a cloud placeholder: reading it
    /// would download it, so its meeting is indexed by title only for now.
    static func stamp(_ meeting: LocalMeeting) -> (stamp: String, local: Bool) {
        var parts = [meeting.title, String(meeting.started.timeIntervalSince1970)]
        var local = true
        let base = meeting.id.path + "/"
        for file in documents {
            var info = stat()
            guard lstat(base + file, &info) == 0 else {
                parts.append("")
                continue
            }
            #if canImport(Darwin)
            let dataless = info.st_flags & UInt32(SF_DATALESS) != 0
            parts.append("\(info.st_size).\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)\(dataless ? "d" : "")")
            if dataless { local = false }
            #else
            parts.append("\(info.st_size).\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec)")
            #endif
        }
        return (parts.joined(separator: "|"), local)
    }

    private static func notes(in dir: URL) -> String? {
        let url = dir.appendingPathComponent("notes.md")
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), info.isRegularFile == true,
              let size = info.fileSize, size <= 1 << 20 else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func stamps() throws -> [String: String] {
        var result = [String: String]()
        let rows = try database.prepare("SELECT folder, stamp FROM meeting")
        while try rows.step() { result[rows.text(0)] = rows.text(1) }
        return result
    }

    private func write(_ entries: [Entry], removing gone: [String] = []) throws {
        try database.run("BEGIN IMMEDIATE")
        do {
            let find = try database.prepare("SELECT id FROM meeting WHERE folder = ?")
            let clear = try database.prepare("DELETE FROM passage WHERE rowid >= ? AND rowid < ?")
            let forget = try database.prepare("DELETE FROM meeting WHERE id = ?")
            let remember = try database.prepare("""
                INSERT INTO meeting(folder, stamp, preview, actions) VALUES(?, ?, ?, ?)
                ON CONFLICT(folder) DO UPDATE SET stamp = excluded.stamp, preview = excluded.preview,
                    actions = excluded.actions RETURNING id
                """)
            let add = try database.prepare("INSERT INTO passage(rowid, text, segment, start_ms) VALUES(?, ?, ?, ?)")
            for folder in gone {
                try find.bind(folder)
                guard try find.step() else { continue }
                let id = find.integer(0)
                try clear.bind(id * Self.span, (id + 1) * Self.span)
                _ = try clear.step()
                try forget.bind(id)
                _ = try forget.step()
            }
            for entry in entries {
                let actions = entry.actions.isEmpty ? "" : String(decoding: try JSONEncoder().encode(entry.actions), as: UTF8.self)
                try remember.bind(entry.folder, entry.stamp, entry.preview, actions)
                guard try remember.step() else { continue }
                let id = remember.integer(0)
                _ = try remember.step()
                try clear.bind(id * Self.span, (id + 1) * Self.span)
                _ = try clear.step()
                var used = [LibraryPassage.Kind: Int]()
                for passage in entry.passages {
                    let slot = passage.kind.slots.lowerBound + used[passage.kind, default: 0]
                    guard passage.kind.slots.contains(slot) else { continue }
                    used[passage.kind, default: 0] += 1
                    try add.bind(id * Self.span + Int64(slot), passage.text, passage.segment.map { Int64($0) },
                                 passage.startMs.map { Int64($0) })
                    _ = try add.step()
                }
            }
            try database.run("COMMIT")
        } catch {
            try? database.run("ROLLBACK")
            throw error
        }
        // Fold the log back into the file when something was taken out, so the old pages are gone too.
        if !gone.isEmpty { try? database.run("PRAGMA wal_checkpoint(TRUNCATE)") }
        let meetings = try database.scalar("SELECT count(*) FROM meeting")
        populated = meetings > 0
    }

    // MARK: - Asking

    /// The first line of each meeting's summary, by folder name, for list rows.
    func previews() throws -> [String: String] {
        var result = [String: String]()
        let rows = try database.prepare("SELECT folder, preview FROM meeting WHERE preview != ''")
        while try rows.step() { result[rows.text(0)] = rows.text(1) }
        return result
    }

    /// Every meeting's action items as its summary recorded them, by folder name. Ticks are not kept here.
    func actions() throws -> [String: [ActionItem]] {
        var result = [String: [ActionItem]]()
        let rows = try database.prepare("SELECT folder, actions FROM meeting WHERE actions != ''")
        while try rows.step() {
            let folder = rows.text(0)
            guard let items = try? JSONDecoder().decode([ActionItem].self, from: Data(rows.text(1).utf8)) else { continue }
            result[folder] = items.map { item in
                var item = item
                item.folder = folder
                return item
            }
        }
        return result
    }

    /// The meetings matching `query`, each with its best passage. Every word
    /// must appear in one passage; the letters typed match the start of a
    /// word. A query that matches a modest number of passages is ranked by
    /// relevance; one that matches nearly everything keeps title matches
    /// first and leaves the rest for the caller to order (score 0).
    /// Cancelling the calling task stops the query.
    nonisolated func search(_ query: String, limit: Int = 200) async throws -> [LibraryHit] {
        try await reader.search(query, limit: limit)
    }

    /// The best matching passages, several per meeting if they earn it. With
    /// `any`, a passage needs only some of the words, which suits a question
    /// asked in plain language. `folder` keeps the search inside one meeting.
    nonisolated func passages(_ query: String, in folder: String? = nil, any: Bool = false,
                              limit: Int = 12) async throws -> [LibraryHit] {
        try await reader.passages(query, folder: folder, any: any, limit: limit)
    }

    /// The FTS5 expression for what someone typed, or nil when it holds no words.
    static func expression(_ query: String, any: Bool = false) -> String? {
        let words = query.split(whereSeparator: \.isWhitespace).compactMap { word -> String? in
            let bare = word.filter { $0 != "\"" && $0 != "\0" }
            return bare.contains { $0.isLetter || $0.isNumber } ? "\"\(bare)\"*" : nil
        }
        return words.isEmpty ? nil : words.prefix(24).joined(separator: any ? " OR " : " ")
    }

    private actor Reader {
        /// Above this many matching passages a query is too broad for relevance to mean much.
        private static let rankable = 4000
        private static let boost: [Double] = [3, 1.6, 1.6, 1]
        private let database: Database

        init(_ database: Database) {
            self.database = database
            database.stopWhenCancelled()
        }

        private struct Row {
            let folder: String
            let rowid: Int64
            var score = 0.0
            var count = 1
            var kind: LibraryPassage.Kind { LibraryPassage.Kind(slot: Int(rowid % LibraryIndex.span)) }
        }

        /// Read the chosen passages and mark where the words fall in them.
        private func hits(_ rows: [Row], needles: [String]) throws -> [LibraryHit] {
            var result = [LibraryHit]()
            let read = try database.prepare("SELECT text, segment, start_ms FROM passage WHERE rowid = ?")
            for row in rows {
                try read.bind(row.rowid)
                guard try read.step() else { continue }
                let text = read.text(0)
                let excerpt = LibraryHit.excerpt(text, needles: needles)
                result.append(LibraryHit(folder: row.folder, kind: row.kind, snippet: excerpt.text, ranges: excerpt.ranges,
                                         text: text, segment: read.optional(1).map { Int($0) + excerpt.line },
                                         startMs: read.optional(2).map { Int($0) }, score: row.score, count: row.count))
            }
            return result
        }

        func passages(_ query: String, folder: String?, any: Bool, limit: Int) throws -> [LibraryHit] {
            guard let expression = LibraryIndex.expression(query, any: any) else { return [] }
            var sql = """
                SELECT m.folder, passage.rowid, bm25(passage) FROM passage
                JOIN meeting m ON m.id = passage.rowid / \(LibraryIndex.span) WHERE passage MATCH ?
                """
            var bounds: Int64?
            if let folder {
                let find = try database.prepare("SELECT id FROM meeting WHERE folder = ?")
                try find.bind(folder)
                guard try find.step() else { return [] }
                bounds = find.integer(0) * LibraryIndex.span
                sql += " AND passage.rowid >= ? AND passage.rowid < ?"
            }
            let statement = try database.prepare(sql + " ORDER BY rank LIMIT ?")
            if let bounds {
                try statement.bind(expression, bounds, bounds + LibraryIndex.span, Int64(limit))
            } else {
                try statement.bind(expression, Int64(limit))
            }
            var rows = [Row]()
            while try statement.step() {
                var row = Row(folder: statement.text(0), rowid: statement.integer(1))
                row.score = -statement.real(2) * Self.boost[row.kind.rawValue]
                rows.append(row)
            }
            return try hits(rows.sorted { $0.score > $1.score }, needles: LibraryHit.needles(query))
        }

        func search(_ query: String, limit: Int) throws -> [LibraryHit] {
            guard let expression = LibraryIndex.expression(query) else { return [] }
            var folders = [Int64: String](), found = [Int64: Row](), total = 0
            let names = try database.prepare("SELECT id, folder FROM meeting")
            while try names.step() { folders[names.integer(0)] = names.text(1) }
            let tally = try database.prepare("""
                SELECT rowid / \(LibraryIndex.span), count(*), min(rowid) FROM passage WHERE passage MATCH ? GROUP BY 1
                """)
            try tally.bind(expression)
            while try tally.step() {
                guard let folder = folders[tally.integer(0)] else { continue }
                var row = Row(folder: folder, rowid: tally.integer(2), count: Int(tally.integer(1)))
                if row.kind == .title { row.score = 1 }
                found[tally.integer(0)] = row
                total += row.count
            }
            if total <= Self.rankable {
                let ranked = try database.prepare("SELECT rowid, bm25(passage) FROM passage WHERE passage MATCH ? ORDER BY rank")
                try ranked.bind(expression)
                var scored = Set<Int64>()
                while try ranked.step() {
                    let rowid = ranked.integer(0), id = rowid / LibraryIndex.span
                    let kind = LibraryPassage.Kind(slot: Int(rowid % LibraryIndex.span))
                    let score = -ranked.real(1) * Self.boost[kind.rawValue]
                    guard let row = found[id], !scored.contains(id) || score > row.score else { continue }
                    scored.insert(id)
                    found[id] = Row(folder: row.folder, rowid: rowid, score: score, count: row.count)
                }
            }
            let order = found.values.sorted { $0.score == $1.score ? $0.folder > $1.folder : $0.score > $1.score }
            let needles = LibraryHit.needles(query)
            return try hits(Array(order.prefix(limit)), needles: needles) + order.dropFirst(limit).map {
                LibraryHit(folder: $0.folder, kind: $0.kind, snippet: "", ranges: [], text: "", segment: nil, startMs: nil,
                           score: $0.score, count: $0.count)
            }
        }
    }
}

/// The few SQLite calls the index needs. Each connection stays inside the actor that owns it.
private final class Database {
    struct Failure: Error, CustomStringConvertible {
        let code: Int32
        let description: String
    }

    private let handle: OpaquePointer

    init(path: String, readOnly: Bool = false) throws {
        var opened: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &opened, flags, nil)
        guard code == SQLITE_OK, let opened else {
            sqlite3_close_v2(opened)
            throw Failure(code: code, description: "can’t open the library index")
        }
        handle = opened
        sqlite3_busy_timeout(handle, 2000)
    }

    deinit { sqlite3_close_v2(handle) }

    /// Abandon a running statement once the task that asked for it is cancelled.
    func stopWhenCancelled() {
        sqlite3_progress_handler(handle, 4000, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }

    func failure(_ code: Int32) -> Error {
        code == SQLITE_INTERRUPT ? CancellationError() : Failure(code: code, description: String(cString: sqlite3_errmsg(handle)))
    }

    func run(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    func scalar(_ sql: String) throws -> Int64 {
        let statement = try prepare(sql)
        return try statement.step() ? statement.integer(0) : 0
    }

    func prepare(_ sql: String) throws -> Statement {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw failure(code) }
        return Statement(statement, in: self)
    }

    final class Statement {
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        private let handle: OpaquePointer
        private let database: Database

        init(_ handle: OpaquePointer, in database: Database) {
            self.handle = handle
            self.database = database
        }

        deinit { sqlite3_finalize(handle) }

        /// Reset and bind every parameter in order: String, Int64, or nil.
        func bind(_ values: Any?...) throws {
            sqlite3_reset(handle)
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let code: Int32
                switch value {
                case let text as String: code = sqlite3_bind_text(handle, index, text, -1, Self.transient)
                case let number as Int64: code = sqlite3_bind_int64(handle, index, number)
                default: code = sqlite3_bind_null(handle, index)
                }
                guard code == SQLITE_OK else { throw database.failure(code) }
            }
        }

        /// Advance one row; false when the statement has finished.
        func step() throws -> Bool {
            switch sqlite3_step(handle) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let code: throw database.failure(code)
            }
        }

        func text(_ column: Int32) -> String { sqlite3_column_text(handle, column).map { String(cString: $0) } ?? "" }
        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }
        func real(_ column: Int32) -> Double { sqlite3_column_double(handle, column) }
        func optional(_ column: Int32) -> Int64? {
            sqlite3_column_type(handle, column) == SQLITE_NULL ? nil : sqlite3_column_int64(handle, column)
        }
    }
}
