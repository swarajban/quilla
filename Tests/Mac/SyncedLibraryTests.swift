import SwiftUI
import Synchronization
import Testing
@testable import quill

private let libraryURL = "https://library.invalid/private"
private let device = LibraryConnection(["base_url": libraryURL], tokenOverride: "synthetic-device")!
private let first = "a0000000-0000-0000-0000-000000000001"
private let second = "a0000000-0000-0000-0000-000000000002"
private let mac = """
{"id":"\(first)","title":"Courtyard film series","source":"mac","startedAt":"2026-06-10T10:00:00.000Z","durationMs":1500000}
"""
private let phone = """
{"id":"\(second)","title":"Projector pickup","source":"ios","startedAt":"2026-06-09T12:00:00Z","durationMs":50000}
"""
private let page = """
{"meetings":[\(mac),\(phone)],"nextOffset":null}
"""
private let detail = """
{"id":"\(first)","title":"Courtyard film series","summary":"## A three-night pilot\\n\\nStart in June, with a screening every Friday.\\n\\n## Next steps\\n\\n- Confirm projector availability\\n- Share the schedule with volunteers","transcript":"[0:00] Ari: Let’s start in June.\\n[0:08] Sam: I’ll check the projector."}
"""

private func response(_ request: URLRequest, _ text: String, status: Int = 200) -> (Data, URLResponse) {
    (Data(text.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
}

private struct SyntheticStore: CredentialStore {
    func read(_ id: UUID, for name: String) -> String? { "synthetic-device" }
    func add(_ value: String, id: UUID, for name: String) throws { Issue.record("Unexpected credential write") }
    func remove(_ id: UUID, for name: String) throws { Issue.record("Unexpected credential removal") }
}

@Suite @MainActor struct SyncedLibraryTests {
    @Test func readingDoesNotEnableSync() async {
        let json: [String: Any] = ["library": ["base_url": libraryURL, "enabled": false] as [String: Any],
                                   "mac_keychain": ["device_token": UUID().uuidString]]
        #expect(Config.libraryConnection(json: json, environment: [:], store: SyntheticStore()) == device)
        #expect(Config.library(json: json, environment: [:], store: SyntheticStore()).destination == nil)
        for environment in [["XAI_API_KEY": device.token], ["QUILL_LIBRARY_TOKEN": "sk-ant-synthetic"]] {
            #expect(Config.libraryConnection(json: json, environment: environment, store: SyntheticStore()) == nil)
        }
        let library = SyncedLibrary(reader: LibraryReader(configuration: { nil }, send: { _ in
            Issue.record("No configured library")
            throw URLError(.badURL)
        }))
        await library.load().value
        #expect(library.error?.contains("Settings") == true)
        let blocked = EngineAccess.$scoped.withValue(true) { LibraryReader().configuration() == nil }
        #expect(blocked)
    }

    @Test func explicitSearchPaginationAndReadOnlyDetail() async throws {
        let requests = Mutex<[URLRequest]>([])
        let library = SyncedLibrary(reader: LibraryReader(configuration: { device }, send: { request in
            let count = requests.withLock { $0.append(request); return $0.count }
            if count == 1 { return response(request, #"{"meetings":[\#(mac)],"nextOffset":1}"#) }
            return response(request, count == 2 ? page : detail)
        }))
        let idle = requests.withLock { $0.isEmpty }
        #expect(idle)
        await library.load("  pilot ?  ").value
        #expect(library.entries.count == 1 && library.nextOffset == 1)
        #expect(library.meeting == nil && library.selected == nil)
        await library.load(more: true).value
        #expect(library.entries.map(\.source) == [.mac, .ios])
        #expect(library.nextOffset == nil)
        await library.open(UUID(uuidString: first)!).value
        #expect(library.meeting?.summary?.contains("pilot") == true)
        #expect(library.meeting?.transcript.contains("[0:08] Sam:") == true)
        let sent = requests.withLock { $0 }
        #expect(sent.map { $0.url!.absoluteString } == ["list", "list", "read"].map { libraryURL + "/api/" + $0 })
        for (index, request) in sent.enumerated() {
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-device")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? NSDictionary)
            if index == 2 {
                #expect(body.isEqual(to: ["id": first]))
            } else {
                #expect(body.isEqual(to: ["query": "pilot ?", "offset": index, "limit": 25]))
            }
        }
        library.close()
        #expect(library.entries.isEmpty && library.query.isEmpty && library.meeting == nil)
    }

    @Test func invalidSearchPageAndForeignResponseAreRejected() async {
        let library = SyncedLibrary(reader: LibraryReader(configuration: { device }, send: { request in
            if String(decoding: request.httpBody!, as: UTF8.self).contains("elsewhere") {
                return response(URLRequest(url: URL(string: "https://elsewhere.invalid/api/list")!), page)
            }
            return response(request, #"{"meetings":[\#(mac)],"nextOffset":0}"#)
        }))
        await library.load(String(repeating: "a", count: 201)).value
        #expect(library.error?.contains("200") == true)
        for search in ["elsewhere", "stalled"] {
            await library.load(search).value
            #expect(library.error != nil && library.entries.isEmpty)
        }
    }

    @Test func failuresDoNotRevealServerTextOrKeepRevokedResults() async {
        for code in [302, 401, 403, 404, 503, 200] {
            let library = SyncedLibrary(reader: LibraryReader(configuration: { device }, send: { request in
                if request.url?.lastPathComponent == "list" { return response(request, page) }
                return response(request, code == 200 ? detail : "private error", status: code)
            }))
            await library.load().value
            await library.open(UUID(uuidString: second)!).value
            #expect(library.meeting == nil)
            #expect(library.error?.contains("private") == false)
            if code == 403 { #expect(library.error?.contains("can upload") == true) }
            if code == 401 || code == 403 { #expect(library.entries.isEmpty) }
        }
    }

    @Test func changingDestinationOrTokenInvalidatesTheWholeSession() async {
        for replacement in [
            LibraryConnection(["base_url": "https://elsewhere.invalid"], tokenOverride: "other")!,
            LibraryConnection(["base_url": libraryURL], tokenOverride: "replacement")!
        ] {
            let current = Mutex(device)
            let calls = Mutex(0)
            let library = SyncedLibrary(reader: LibraryReader(configuration: { current.withLock { $0 } }, send: { request in
                calls.withLock { $0 += 1 }
                if request.url?.lastPathComponent == "list" { return response(request, page) }
                current.withLock { $0 = replacement }
                return response(request, detail)
            }))
            await library.load().value
            #expect(library.entries.count == 2)
            await library.open(UUID(uuidString: first)!).value
            #expect(library.error?.contains("changed") == true)
            #expect(library.entries.isEmpty && library.meeting == nil)
            await library.load("private search").value
            let count = calls.withLock { $0 }
            #expect(count == 2)
        }
    }

    @Test func cancelledRequestsCannotRestoreOldResults() async {
        let started = AsyncStream.makeStream(of: Void.self)
        let resume = AsyncStream.makeStream(of: Void.self)
        let library = SyncedLibrary(reader: LibraryReader(configuration: { device }, send: { request in
            if String(decoding: request.httpBody!, as: UTF8.self).contains("old") {
                started.continuation.yield()
                for await _ in resume.stream { break }
                return response(request, page)
            }
            return response(request, #"{"meetings":[]}"#)
        }))
        let pending = library.load("old")
        for await _ in started.stream { break }
        await library.load("new").value
        resume.continuation.finish()
        await pending.value
        #expect(library.entries.isEmpty && library.query == "new" && library.error == nil)
    }

    @Test func renderSyncedMeetings() async throws {
        guard let path = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let browser = SyncedLibrary(reader: LibraryReader(configuration: { device }, send: { request in
            if request.url?.lastPathComponent == "list" { return response(request, page) }
            if String(decoding: request.httpBody!, as: UTF8.self).contains(first) { return response(request, detail) }
            return response(request, #"{"id":"\#(second)","title":"Projector pickup","summary":null,"transcript":"[0:00] Pickup starts at ten.\n[0:15] Bring a spare cable."}"#)
        }))
        await browser.load().value
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: SyncedMeetingsView(browser: browser))
        view.sizingOptions = []
        window.contentView = view
        window.orderFront(nil)
        for id in [first, second] {
            await browser.open(UUID(uuidString: id)!).value
            try #require(browser.meeting != nil)
            let summary = id == first
            if !summary { window.setContentSize(NSSize(width: 760, height: 470)) }
            window.appearance = NSAppearance(named: summary ? .aqua : .darkAqua)
            try await Task.sleep(for: .milliseconds(400))
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: output.appendingPathComponent(summary ? "synced-summary.png" : "synced-transcript.png"))
        }
    }
}
