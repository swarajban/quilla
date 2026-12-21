import Foundation

guard CommandLine.arguments.count == 4 else { exit(64) }
let stage = URL(fileURLWithPath: CommandLine.arguments[1])
let app = CommandLine.arguments[2]
guard stage.lastPathComponent.hasPrefix(".quill."),
      stage.deletingLastPathComponent().appendingPathComponent("quill.app").path == app else { exit(64) }
let candidate = stage.appendingPathComponent("quill.app").path
let register = URL(fileURLWithPath: CommandLine.arguments[3])

func registerApp() throws {
    let task = Process()
    task.executableURL = register
    task.arguments = ["-f", app]
    try task.run()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
        throw Failure("lsregister exited \(task.terminationStatus)")
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func replaceApp() throws {
    var keepStage = false
    defer { if !keepStage { try? FileManager.default.removeItem(at: stage) } }
    let lock = FileManager.default.temporaryDirectory.appendingPathComponent("quill.lock")
    let fd = open(lock.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Failure("Cannot open recorder lock: \(lock.path)") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        throw Failure("Recorder busy. Quit Quilla between meetings and retry.")
    }

    var info = stat()
    let upgrade = lstat(app, &info) == 0
    guard (upgrade ? info.st_mode & S_IFMT == S_IFDIR : errno == ENOENT) else {
        throw Failure("Refusing to replace unexpected destination: \(app)")
    }
    let flags = UInt32(upgrade ? RENAME_SWAP : RENAME_EXCL)
    guard renamex_np(candidate, app, flags) == 0 else {
        throw Failure("Cannot publish \(app): \(String(cString: strerror(errno)))")
    }
    keepStage = upgrade
    do {
        try registerApp()
    } catch {
        guard renamex_np(app, candidate, flags) == 0 else {
            throw Failure("\(error); rollback failed. Inspect \(app) and \(stage.path) before retrying.")
        }
        keepStage = false
        if upgrade {
            do { try registerApp() } catch {
                throw Failure("Original restored, but LaunchServices registration failed: \(error)")
            }
        }
        throw error
    }
    print("✓ packaged \(app)")
    if upgrade { print("Previous app retained at \(candidate)") }
}

do {
    try replaceApp()
} catch {
    FileHandle.standardError.write(Data("Packaging failed: \(error)\n".utf8))
    exit(1)
}
