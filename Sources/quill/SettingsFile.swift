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
            throw SettingsError.file
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1 else { throw SettingsError.file }
        return try handle.readToEnd() ?? Data()
    }

    func check() throws {
        guard try Self.read(url) == original else { throw SettingsError.conflict }
    }

    func write(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw SettingsError.file }
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw SettingsError.conflict }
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
}
