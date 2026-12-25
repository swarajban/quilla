import ArgumentParser
import Foundation

/// Manage quill's LaunchAgent so the daemon starts at login.
struct Install: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Install or remove the launch-at-login LaunchAgent."
    )

    @Flag(name: .long, help: "Register quill to start at login.")
    var launchAtLogin: Bool = false

    @Flag(name: .long, help: "Remove the launch-at-login agent.")
    var uninstall: Bool = false

    func run() throws {
        if launchAtLogin == uninstall {
            FileHandle.standardError.write(Data(
                "specify exactly one of --launch-at-login or --uninstall\n".utf8
            ))
            throw ExitCode(64)
        }

        let agent = LaunchAgent(
            home: FileManager.default.homeDirectoryForCurrentUser,
            lock: FileManager.default.temporaryDirectory.appendingPathComponent("quill.lock"),
            launchctl: URL(fileURLWithPath: "/bin/launchctl")
        )
        if uninstall {
            try agent.remove()
        } else {
            try agent.install(binary: resolveBinaryPath())
        }
    }

    private func resolveBinaryPath() throws -> String {
        // Prefer the packaged app bundle — bundle identity is what owns
        // notifications and keeps TCC grants stable. Then /usr/local/bin,
        // then wherever this binary actually is (dev).
        let bundled = NSHomeDirectory() + "/Applications/quill.app/Contents/MacOS/quill"
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let candidate = "/usr/local/bin/quill"
        if FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        // Fall back to the running executable's resolved path.
        let argv0 = CommandLine.arguments.first ?? "quill"
        if argv0.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: argv0) {
            FileHandle.standardError.write(Data(
                "note: /usr/local/bin/quill not found; using \(argv0)\n".utf8
            ))
            return argv0
        }
        FileHandle.standardError.write(Data(
            "couldn't locate the quill binary. install it to /usr/local/bin/quill first.\n".utf8
        ))
        throw ExitCode(1)
    }
}

struct LaunchAgent {
    let home: URL
    let lock: URL
    let launchctl: URL

    private let label = "com.swarajban.quill"
    private var domain: String { "gui/\(getuid())" }
    private var service: String { "\(domain)/\(label)" }
    var plistURL: URL { home.appendingPathComponent("Library/LaunchAgents/\(label).plist") }

    private func lockLoginJob() throws -> RecorderLock {
        guard let change = try RecorderLock(at: lock.appendingPathExtension("install")) else {
            throw ValidationError("Another login job change is in progress.")
        }
        return change
    }

    /// Logs live with the user's other app logs. `/tmp` is emptied at every
    /// boot and its file names can be claimed by another account first.
    var logs: URL { Self.logDirectory(home) }

    private static func logDirectory(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Logs/Quilla", isDirectory: true)
    }

    static func trimLogs(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         output: Int32 = STDOUT_FILENO, error: Int32 = STDERR_FILENO) {
        let directory = logDirectory(home)
        var parent = stat()
        guard lstat(directory.path, &parent) == 0, parent.st_mode & S_IFMT == S_IFDIR,
              parent.st_uid == geteuid(), parent.st_mode & 0o077 == 0 else { return }
        for (fd, name) in [(output, "quill.out.log"), (error, "quill.err.log")] {
            var stream = stat()
            var target = stat()
            guard fstat(fd, &stream) == 0, stream.st_mode & S_IFMT == S_IFREG,
                  stream.st_uid == geteuid(), stream.st_nlink == 1, stream.st_size > 1_048_576,
                  lstat(directory.appendingPathComponent(name).path, &target) == 0,
                  stream.st_dev == target.st_dev, stream.st_ino == target.st_ino else { continue }
            if ftruncate(fd, 0) == 0 { _ = lseek(fd, 0, SEEK_SET) }
        }
    }

    func job(binary: String, logs: String) throws -> Data {
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [binary, "run", "--background"],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false] as [String: Any],
            "ProcessType": "Interactive",
            "StandardOutPath": logs + "/quill.out.log",
            "StandardErrorPath": logs + "/quill.err.log",
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    func install(binary: String) throws {
        let change = try lockLoginJob()
        defer { withExtendedLifetime(change) {} }
        let url = plistURL
        let data = try job(binary: binary, logs: logs.path)
        let previous = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        var logPath = logs.path
        if try isLoaded() {
            // A job registered before logs moved keeps writing to /tmp until it
            // is uninstalled and installed again; it is still the same job.
            let earlier = try job(binary: binary, logs: "/tmp")
            guard previous == data || previous == earlier else {
                throw ValidationError("Different login job already loaded. Quit Quilla and uninstall it before changing the job.")
            }
            if previous == earlier { logPath = "/tmp" }
            guard try RecorderLock(at: lock) != nil else {
                print("Login job already registered; recorder busy, no restart requested.")
                return
            }
            try runLaunchctl(["kickstart", service])
        } else {
            guard try RecorderLock(at: lock) != nil else {
                throw ValidationError("Quit Quilla between meetings before installing the login job.")
            }
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            do {
                try runLaunchctl(["bootstrap", domain, url.path])
            } catch {
                if let previous {
                    try previous.write(to: url, options: .atomic)
                } else {
                    try FileManager.default.removeItem(at: url)
                }
                throw error
            }
        }
        print("✓ launch-at-login registered; startup requested, process health not checked")
        print("  plist:  \(url.path)")
        print("  binary: \(binary)")
        print("  logs:   \(logPath)/quill.out.log, \(logPath)/quill.err.log")
    }

    func remove() throws {
        let change = try lockLoginJob()
        defer { withExtendedLifetime(change) {} }
        let hasPlist = FileManager.default.fileExists(atPath: plistURL.path)
        let loaded = try isLoaded()
        guard hasPlist || loaded else {
            print("nothing to remove (no agent at \(plistURL.path))")
            return
        }
        guard let recorder = try RecorderLock(at: lock) else {
            throw ValidationError("Quit Quilla between meetings before removing the login job.")
        }
        defer { withExtendedLifetime(recorder) {} }
        if loaded { try runLaunchctl(["bootout", service]) }
        if hasPlist { try FileManager.default.removeItem(at: plistURL) }
        print("✓ launch-at-login removed")
    }

    private func isLoaded() throws -> Bool {
        try runLaunchctl(["print", service], allowMissing: true) == 0
    }

    @discardableResult
    private func runLaunchctl(_ args: [String], allowMissing: Bool = false) throws -> Int32 {
        let task = Process()
        task.executableURL = launchctl
        task.arguments = args
        let errPipe = Pipe()
        task.standardError = errPipe
        task.standardOutput = FileHandle.nullDevice
        try task.run()
        let err = String(
            data: errPipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        task.waitUntilExit()
        let status = task.terminationStatus
        guard status == 0 || (allowMissing && status == 113) else {
            throw ValidationError("launchctl \(args[0]) exited \(status): \(err)")
        }
        return status
    }
}
