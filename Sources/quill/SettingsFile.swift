import Foundation

struct SettingsFile {
    let url: URL
    let original: Data?
    let json: [String: Any]

    init(url: URL) throws {
        self.url = url
        original = try Self.read(url)
        if let original {
            guard let object = try? JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw SettingsError.malformed
            }
            json = object
        } else {
            json = [:]
        }
    }

    private static func read(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw errno == ELOOP ? SettingsError.link : SettingsError.file
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            throw SettingsError.file
        }
        guard info.st_nlink == 1 else { throw SettingsError.link }
        return try handle.readToEnd() ?? Data()
    }

    func check() throws {
        guard try Self.read(url) == original else { throw SettingsError.conflict }
    }

    static func withDirectoryLock(at parent: URL, _ body: (Int32) throws -> Void) throws {
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw SettingsError.file }
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw SettingsError.conflict }
        defer { _ = flock(directory, LOCK_UN) }
        try body(directory)
    }

    func write(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Self.withDirectoryLock(at: parent) { directory in
            try replace(with: data, in: parent)
            fsync(directory)
        }
    }

    private func replace(with data: Data, in parent: URL) throws {
        // Every writer holds this lock for as long as its temporary file exists,
        // so any still here was left by a save that never finished.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        where name.hasPrefix(".settings-") && UUID(uuidString: String(name.dropFirst(".settings-".count))) != nil {
            unlink(parent.appendingPathComponent(name).path)
        }
        let temp = parent.appendingPathComponent(".settings-\(UUID().uuidString)")
        let fd = open(temp.path, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SettingsError.file }
        defer { unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        try check()
        let flags = original == nil ? UInt32(RENAME_EXCL) : 0
        guard renamex_np(temp.path, url.path, flags) == 0 else {
            throw errno == EEXIST ? SettingsError.conflict : SettingsError.file
        }
    }

    /// Move a settings file that can't be used out of the way, unchanged, so
    /// that new settings can be saved. Returns where it went.
    static func setAside(_ url: URL, now: Date = Date()) throws -> URL {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let name = url.deletingPathExtension().lastPathComponent + ".unusable-" + format.string(from: now)
        for attempt in 0..<100 {
            let target = url.deletingLastPathComponent()
                .appendingPathComponent(attempt == 0 ? "\(name).json" : "\(name)-\(attempt).json")
            if renamex_np(url.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            guard errno == EEXIST else { break }
        }
        throw SettingsError.file
    }

    /// Save fresh bookmarks for folders whose saved ones macOS reports stale
    /// (the folder was moved or renamed, or the Mac was restored). The folders
    /// still resolved for this launch, so the user never has to choose them
    /// again. Returns whether anything was renewed.
    @discardableResult
    static func renewStaleBookmarks(at url: URL, folders: FolderAccess,
                                    bookmark: (URL) throws -> String = FolderAccess.bookmark) -> Bool {
        guard folders.stale, let file = try? SettingsFile(url: url),
              ConfigSchema.invalidKey(in: file.json) == nil, folders.matches(file.json) else { return false }
        var json = file.json
        var bookmarks = json["mac_bookmarks"] as? [String: Any] ?? [:]
        var renewed = false
        for (key, folder) in [("recordings_dir", folders.recordings), ("notes_dir", folders.notes)] {
            guard let folder else { continue }
            guard let fresh = try? bookmark(folder) else { return false }
            bookmarks[key] = fresh
            renewed = true
        }
        guard renewed else { return false }
        json["mac_bookmarks"] = bookmarks
        return (try? file.write(json)) != nil
    }
}
