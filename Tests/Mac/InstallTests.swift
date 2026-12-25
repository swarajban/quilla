import Foundation
import Testing
@testable import quill

private struct LoginFixture {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("Test home \(UUID())")
    let agent: LaunchAgent
    var binary: String { home.appendingPathComponent("Applications/quill.app/Contents/MacOS/quill").path }
    var calls: [String] {
        get throws { try String(contentsOf: home.appendingPathComponent("calls"), encoding: .utf8)
            .components(separatedBy: "\n").filter { !$0.isEmpty } }
    }

    init() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let fake = home.appendingPathComponent("fake launchctl")
        agent = LaunchAgent(home: home, lock: home.appendingPathComponent("quill.lock"), launchctl: fake)
        try """
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        printf '%s\\n' "$1" >> calls
        if test -f "fail-$1"; then echo "simulated failure" >&2; exit 5; fi
        case "$1" in
          print) test -f loaded || exit 113 ;;
          bootstrap) test "$#" -eq 3 && test -f "$3" || exit 7; touch loaded ;;
          kickstart) test "$#" -eq 2 && test -f loaded || exit 7 ;;
          bootout) rm loaded ;;
          *) exit 8 ;;
        esac
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
    }

    func fail(_ command: String) throws {
        try Data().write(to: home.appendingPathComponent("fail-\(command)"))
    }

    func clean() { try? FileManager.default.removeItem(at: home) }
}

@Test func loginBootstrapFailureRestoresPreviousState() throws {
    let f = try LoginFixture()
    defer { f.clean() }
    try f.fail("bootstrap")
    let url = f.agent.plistURL
    #expect(throws: (any Error).self) { try f.agent.install(binary: f.binary) }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    let original = Data("previous job".utf8)
    try original.write(to: url)
    #expect(throws: (any Error).self) { try f.agent.install(binary: f.binary) }
    #expect(try Data(contentsOf: url) == original)
    #expect(try f.calls == ["print", "bootstrap", "print", "bootstrap"])
    try FileManager.default.removeItem(at: f.home.appendingPathComponent("fail-bootstrap"))
    try f.agent.install(binary: f.binary)
    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
    #expect(plist?["ProgramArguments"] as? [String] == [f.binary, "run", "--background"])
    #expect(plist?["Label"] as? String == "com.swarajban.quill")
    try f.agent.install(binary: f.binary)
    #expect(try f.calls.suffix(2) == ["print", "kickstart"])
    try f.agent.remove()
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test func loginDoesNotInterruptARecorderOrHideLaunchctlErrors() throws {
    let f = try LoginFixture()
    defer { f.clean() }
    try f.agent.install(binary: f.binary)
    let original = try Data(contentsOf: f.agent.plistURL)
    do {
        let change = try #require(try RecorderLock(at: f.agent.lock.appendingPathExtension("install")))
        defer { withExtendedLifetime(change) {} }
        #expect(throws: (any Error).self) { try f.agent.install(binary: f.binary) }
        #expect(throws: (any Error).self) { try f.agent.remove() }
        #expect(try f.calls == ["print", "bootstrap"])
    }
    do {
        let recorder = try #require(try RecorderLock(at: f.agent.lock))
        defer { withExtendedLifetime(recorder) {} }
        try f.agent.install(binary: f.binary)
        #expect(throws: (any Error).self) { try f.agent.remove() }
        #expect(try f.calls == ["print", "bootstrap", "print", "print"])
    }
    #expect(throws: (any Error).self) { try f.agent.install(binary: "/other/quill") }
    try f.fail("kickstart")
    #expect(throws: (any Error).self) { try f.agent.install(binary: f.binary) }
    try f.fail("bootout")
    #expect(throws: (any Error).self) { try f.agent.remove() }
    try f.fail("print")
    #expect(throws: (any Error).self) { try f.agent.remove() }
    #expect(try f.calls.suffix(5) == ["print", "kickstart", "print", "bootout", "print"])
    #expect(try Data(contentsOf: f.agent.plistURL) == original)
}

@Test func loginCanRecoverFromLoadedJobWithoutAPlist() throws {
    let f = try LoginFixture()
    defer { f.clean() }
    try f.agent.install(binary: f.binary)
    try FileManager.default.removeItem(at: f.agent.plistURL)
    #expect(throws: (any Error).self) { try f.agent.install(binary: f.binary) }
    try f.agent.remove()
    try f.agent.install(binary: f.binary)
    #expect(try f.calls.suffix(4) == ["print", "bootout", "print", "bootstrap"])
}

@Test func releasedLockIsFreeWhileASpawnedChildStillHoldsItsDescriptor() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lock \(UUID())")
    defer { try? FileManager.default.removeItem(at: url) }
    var lock = try RecorderLock(at: url)
    #expect(lock != nil)
    var target = stat()
    let found = stat(url.path, &target)
    #expect(found == 0)
    let inherited = try #require((0..<min(getdtablesize(), 4096)).first { descriptor in
        var info = stat()
        return fstat(descriptor, &info) == 0 && info.st_dev == target.st_dev && info.st_ino == target.st_ino
    }.map { dup($0) })
    defer { close(inherited) }
    #expect(try RecorderLock(at: url) == nil)
    lock = nil
    #expect(try RecorderLock(at: url) != nil)
}

@Test func startupTrimsOnlyLargePrivateAgentLogStreams() throws {
    let f = try LoginFixture()
    defer { f.clean() }
    let files = FileManager.default
    try files.createDirectory(at: f.agent.logs, withIntermediateDirectories: true,
                              attributes: [.posixPermissions: 0o700])
    let log = f.agent.logs.appendingPathComponent("quill.err.log")
    let other = f.home.appendingPathComponent("other")
    let large = Data(count: 1_048_577)
    try large.write(to: log)
    try large.write(to: other)
    let stream = try FileHandle(forWritingTo: log)
    let unrelated = try FileHandle(forWritingTo: other)
    defer { try? stream.close(); try? unrelated.close() }
    try stream.seekToEnd()
    try files.createSymbolicLink(at: f.agent.logs.appendingPathComponent("quill.out.log"), withDestinationURL: other)
    try files.linkItem(at: log, to: f.home.appendingPathComponent("linked"))
    LaunchAgent.trimLogs(home: f.home, output: unrelated.fileDescriptor, error: stream.fileDescriptor)
    #expect(try Data(contentsOf: log) == large)
    try files.removeItem(at: f.home.appendingPathComponent("linked"))
    LaunchAgent.trimLogs(home: f.home, output: unrelated.fileDescriptor, error: stream.fileDescriptor)
    try stream.write(contentsOf: Data("new".utf8))
    LaunchAgent.trimLogs(home: f.home, output: unrelated.fileDescriptor, error: stream.fileDescriptor)
    #expect(try Data(contentsOf: log) == Data("new".utf8))
    #expect(try Data(contentsOf: other) == large)
}

@Test func loginJobLogsLiveInTheUsersLibraryAndAnEarlierJobStillCounts() throws {
    let f = try LoginFixture()
    defer { f.clean() }
    try f.agent.install(binary: f.binary)
    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: f.agent.plistURL), format: nil) as? [String: Any]
    let logs = f.home.appendingPathComponent("Library/Logs/Quilla").path
    #expect(plist?["StandardOutPath"] as? String == logs + "/quill.out.log")
    #expect(plist?["StandardErrorPath"] as? String == logs + "/quill.err.log")
    #expect(try FileManager.default.attributesOfItem(atPath: logs)[.posixPermissions] as? Int == 0o700)

    let earlier = try f.agent.job(binary: f.binary, logs: "/tmp")
    try earlier.write(to: f.agent.plistURL)
    try f.agent.install(binary: f.binary)
    #expect(try Data(contentsOf: f.agent.plistURL) == earlier)
    #expect(try f.calls.suffix(2) == ["print", "kickstart"])
    #expect(throws: (any Error).self) { try f.agent.install(binary: "/other/quill") }

    try f.agent.remove()
    try f.agent.install(binary: f.binary)
    #expect(try Data(contentsOf: f.agent.plistURL) == f.agent.job(binary: f.binary, logs: logs))
}
