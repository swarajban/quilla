import Foundation
import Testing
@testable import quill

private struct MCPFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }

    func add(_ title: String, _ pins: MCPObject = ["summary_destination": "anthropic"],
             revision: UUID? = nil) throws -> URL {
        let dir = root.appendingPathComponent("2026-06-01-0915-\(title)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var meta: MCPObject = ["started": "2026-06-01T09:15:00Z", "duration_seconds": 300, "files": [:] as MCPObject]
        for (key, value) in pins { meta[key] = value }
        meta["recordingRevision"] = revision?.uuidString
        try write(meta, to: "meta.json", in: dir)
        try write(["title": title], to: "user.json", in: dir)
        return dir
    }

    func write(_ json: MCPObject, to name: String, in dir: URL) throws {
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    func tree() throws -> [String: Data] {
        var files = [String: Data]()
        for case let url as URL in try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)) {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if info.isRegularFile == true && info.isSymbolicLink != true { files[url.path] = try Data(contentsOf: url) }
        }
        return files
    }

    func library(older: Bool = false) -> MCPLibrary {
        MCPLibrary(root: root, provider: "anthropic", includeOlder: older)
    }
}

private func run(_ library: MCPLibrary, _ tool: MCPTool, _ args: MCPObject = [:]) throws -> MCPObject {
    try library.call(tool, MCPArguments(tool: tool, input: args))
}

private func rows(_ library: MCPLibrary, _ tool: MCPTool = .list, _ args: MCPObject = [:]) throws -> [MCPObject] {
    let page = try run(library, tool, args)
    return try #require(page[tool == .actions ? "actionItems" : "meetings"] as? [MCPObject])
}

@Test func localMCPOnlyExposesEligibleMeetings() throws {
    let fixture = try MCPFixture()
    defer { fixture.clean() }
    let allowed = try fixture.add("Allowed")
    let older = try fixture.add("Legacy", [:])
    try fixture.write(["text": ["anthropic": "previous"]], to: "consent.json", in: older)
    _ = try fixture.add("Unpinned", [:])
    _ = try fixture.add("Off", ["summary_destination": "disabled"])
    _ = try fixture.add("Other", ["summary_destination": "xai"])
    _ = try fixture.add("Never", ["summary_destination": "anthropic", "transcription_policy": "recordOnly"])
    _ = try fixture.add("Null", ["summary_destination": NSNull()])
    _ = try fixture.add("Broken", ["transcription_policy": 12])
    _ = try fixture.add("Unknown", ["summary_destination": "unknown"])
    let interrupted = try fixture.add("Interrupted")
    try Data().write(to: CaptureMarker.file(in: interrupted))
    let live = try fixture.add("Live")
    let hold = ActiveCaptures.begin(live)
    defer { hold.end() }
    let linked = try fixture.add("Linked")
    try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("notes.md"),
        withDestinationURL: older.appendingPathComponent("meta.json"))
    try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("Alias"), withDestinationURL: allowed)
    let before = try fixture.tree()
    let library = fixture.library()
    let list = try rows(library)
    #expect(list.compactMap { $0["title"] as? String } == ["Allowed"])
    let included = try rows(fixture.library(older: true)).compactMap { $0["title"] as? String }
    #expect(included.sorted() == ["Allowed", "Legacy", "Unpinned"])
    #expect(try rows(library, .search, ["query": "never"]).isEmpty)
    #expect(try fixture.tree() == before)
    let id = try #require(list.first?["id"] as? String)
    try Data().write(to: CaptureMarker.file(in: allowed))
    #expect(throws: MCPFailure.missing) { try run(library, .meeting, ["id": id]) }
    try FileManager.default.removeItem(at: CaptureMarker.file(in: allowed))
    _ = try fixture.add("Allowed", ["summary_destination": "disabled"])
    #expect(throws: MCPFailure.missing) { try run(library, .transcript, ["id": id]) }
}

@Test func localMCPSearchAndPagesAreReadOnly() throws {
    let fixture = try MCPFixture()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard")
    let transcript = Transcript(engine: "fixture", model: "", created_at: "", segments: [
        .init(speaker: "me", start_ms: 1000, end_ms: 2000, text: "Café 📌 this evening")
    ])
    try transcript.write(to: dir)
    try "## Plans\n\nScreening".write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    try "a📌bc".write(to: dir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    try fixture.write(["action_items": [["text": "Call", "owner": "Lee"], ["text": "Review", "due": "Friday"]]],
                      to: "insights.json", in: dir)
    let library = fixture.library()
    let before = try fixture.tree()
    #expect(try rows(library, .list, ["source": "ios"]).isEmpty)
    #expect(try rows(library, .list, ["before": "2026-06-01T09:15:00Z"]).isEmpty)
    let list = try rows(library, .list, ["from": "2026-06-01T09:15:00.000Z"])
    let id = try #require(list.first?["id"] as? String)
    #expect(list.first?["durationMs"] as? Int == 300000)
    let hits = try rows(library, .search, ["query": "court scre café"])
    #expect(hits.first?["id"] as? String == id)
    #expect((hits.first?["excerpt"] as? String)?.contains("Café") == true)
    #expect(try rows(library, .search, ["query": "afe"]).isEmpty)
    let result = try run(library, .meeting, ["id": id])
    #expect(result["transcript"] as? String == transcript.summaryText)
    #expect(result["summary"] as? String == "## Plans\n\nScreening")
    let page = try run(library, .notes, ["id": id, "limit": 2])
    #expect(page["text"] as? String == "a📌")
    #expect(page["nextOffset"] as? Int == 2)
    let end = try run(library, .notes, ["id": id, "limit": 2, "offset": 2])
    #expect(end["text"] as? String == "bc")
    #expect(end["nextOffset"] is NSNull)
    #expect(try rows(library, .actions, ["limit": 1]).first?["owner"] as? String == "Lee")
    #expect(try rows(library, .actions, ["offset": 1]).first?["due"] as? String == "Friday")
    #expect(try fixture.tree() == before)
}

@Test func localMCPRejectsMalformedArgumentsAndStaleRevisions() throws {
    let fixture = try MCPFixture()
    defer { fixture.clean() }
    let dir = try fixture.add("New", revision: UUID())
    try Transcript(engine: "fixture", model: "", created_at: "", segments: [
        .init(speaker: "me", start_ms: 0, end_ms: 1000, text: "Previous")
    ]).write(to: dir)
    try "Previous".write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    try fixture.write(["action_items": [["text": "Previous"]]], to: "insights.json", in: dir)
    let library = fixture.library()
    let id = try #require(try rows(library).first?["id"] as? String)
    #expect(try rows(library, .actions).isEmpty)
    let stale = try run(library, .meeting, ["id": id])
    #expect(stale["transcript"] as? String == "")
    #expect(stale["summary"] is NSNull)
    let bad: [MCPObject] = [["limit": 0], ["limit": true], ["offset": -1], ["offset": 2.2],
                            ["source": "web"], ["before": "yesterday"], ["includeOlder": true]]
    for args in bad {
        #expect(throws: MCPFailure.arguments) { try run(library, .list, args) }
    }
    #expect(throws: MCPFailure.arguments) { try run(library, .notes, ["id": "../meta.json"]) }
    #expect(throws: MCPFailure.arguments) { try run(library, .search, ["query": "   "]) }
}

@Test func localMCPStdioProtocolAndDiscovery() throws {
    let fixture = try MCPFixture()
    defer { fixture.clean() }
    let server = MCPServer(library: fixture.library())
    func send(_ request: MCPObject) throws -> MCPObject? {
        try server.response(to: JSONSerialization.data(withJSONObject: request))
    }
    func code(_ reply: MCPObject?) -> Int? {
        (reply?["error"] as? MCPObject)?["code"] as? Int
    }
    #expect(code(server.response(to: Data("{".utf8))) == -32700)
    #expect(try code(send(["jsonrpc": "2.0", "method": "tools/list", "id": 1])) == -32002)
    let hello = try send(["jsonrpc": "2.0", "method": "initialize", "id": "init",
                          "params": ["protocolVersion": "2025-06-18", "capabilities": [:] as MCPObject,
                                     "clientInfo": ["name": "test", "version": "1"]]])
    #expect(hello?["id"] as? String == "init")
    #expect((hello?["result"] as? MCPObject)?["protocolVersion"] as? String == "2025-06-18")
    #expect(try send(["jsonrpc": "2.0", "method": "notifications/initialized"]) == nil)
    let list = try send(["jsonrpc": "2.0", "method": "tools/list", "id": 2])
    let tools = try #require((list?["result"] as? MCPObject)?["tools"] as? [MCPObject])
    #expect(tools.compactMap { $0["name"] as? String } == MCPTool.allCases.map(\.rawValue))
    #expect(tools.allSatisfy { ($0["annotations"] as? [String: Bool])?["readOnlyHint"] == true })
    #expect(try code(send(["jsonrpc": "2.0", "method": "tools/call", "id": 3,
                           "params": ["name": "delete_meeting"]])) == -32602)
    let reply = try send(["jsonrpc": "2.0", "method": "tools/call", "id": 4,
                          "params": ["name": "list_meetings", "arguments": ["limit": 25]]])
    let result = try #require(reply?["result"] as? MCPObject)
    let output = try #require(result["structuredContent"] as? MCPObject)
    #expect((output["meetings"] as? [MCPObject])?.isEmpty == true)
    #expect(output["nextOffset"] is NSNull)
}

@Test func localMCPIndexCannotReturnStaleOrExcludedContent() async throws {
    let fixture = try MCPFixture()
    defer { fixture.clean() }
    let temporary = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(temporary) }
    let cache = URL(fileURLWithPath: String(cString: temporary), isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: cache) }
    let path = cache.appendingPathComponent("index.sqlite")
    let index = try #require(LibraryIndex(at: path))
    let dir = try fixture.add("First")
    _ = try fixture.add("Hidden", ["summary_destination": "disabled"])
    let summary = dir.appendingPathComponent("summary.md")
    try "Original".write(to: summary, atomically: true, encoding: .utf8)
    let meetings = try await LocalMeeting.scan(fixture.root)
    _ = try await index.sync(meetings)
    let library = MCPLibrary(root: fixture.root, provider: "anthropic", includeOlder: true, index: path)
    #expect(MCPIndex.exclusions(at: path, needles: ["unknown"]).count == 2)
    let alias = cache.appendingPathComponent("alias.sqlite")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: path)
    #expect(MCPIndex.exclusions(at: alias, needles: ["unknown"]).isEmpty)
    #expect(try rows(library, .search, ["query": "hidden"]).isEmpty)
    #expect(try rows(library, .search, ["query": "original"]).count == 1)
    try "Now updated".write(to: summary, atomically: true, encoding: .utf8)
    _ = try fixture.add("Updated")
    #expect(try rows(library, .search, ["query": "original"]).isEmpty)
    #expect(try rows(library, .search, ["query": "updated"]).count == 2)

    let unnamed = try fixture.add("2")
    try FileManager.default.removeItem(at: unnamed.appendingPathComponent(MeetingSidecar.user))
    try fixture.write(["title": "Privatecalendar"], to: MeetingSidecar.context, in: unnamed)
    try fixture.write(["title": "Shareable"], to: MeetingSidecar.insights, in: unnamed)
    let refreshed = try await LocalMeeting.scan(fixture.root)
    _ = try await index.sync(refreshed)
    let localHits = try await index.search("privatecalendar")
    #expect(localHits.map(\.folder) == [unnamed.lastPathComponent])
    for client in [fixture.library(), library] {
        let listed = try rows(client)
        #expect(!listed.contains { $0["title"] as? String == "Privatecalendar" })
        let id = try #require(listed.first { $0["title"] as? String == "Shareable" }?["id"] as? String)
        #expect(try run(client, .meeting, ["id": id])["title"] as? String == "Shareable")
        #expect(try rows(client, .search, ["query": "privatecalendar"]).isEmpty)
        #expect(try rows(client, .search, ["query": "shareable"]).count == 1)
    }
}
