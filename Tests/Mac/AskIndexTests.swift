import AppKit
import Testing
@testable import quill

@MainActor private func eventually(_ seconds: Double = 10, _ ready: () async -> Bool) async throws {
    for _ in 0..<Int(seconds * 20) {
        if await ready() { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(await ready())
}

/// A library large enough that Ask shortlists meetings through the library's
/// real search index instead of reading every transcript.
@MainActor @Test func askShortlistsThroughTheLibraryIndex() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let state = FileManager.default.temporaryDirectory.appendingPathComponent("ask-index-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: state) }
    var needle: URL?
    for index in 0..<48 {
        let dir = try fixture.add("Planning session \(index)", index + 1)
        let text = index == 31 ? "The heron budget for the lighthouse repair is forty thousand."
            : "We went through schedules, rooms and catering for session \(index)."
        try fixture.save([.init(speaker: "me", start_ms: 2_000, end_ms: 6_000, text: text)], in: dir)
        let url = dir.appendingPathComponent("meta.json")
        var meta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        meta["transcription_policy"] = "xai"
        meta["summary_destination"] = "anthropic"
        try JSONSerialization.data(withJSONObject: meta).write(to: url)
        if index == 31 { needle = dir }
    }
    let library = MeetingLibrary(root: fixture.root)
    let location = LibraryIndex.location(for: fixture.root)
    defer {
        if let location { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: location.path + suffix) } }
    }
    library.refresh()
    try await eventually { !library.loading && library.meetings.count == 48 }
    // The library fills its index in the background; wait until a fresh handle can find the one matching meeting.
    try await eventually {
        guard let index = LibraryIndex(at: location) else { return false }
        return ((try? await index.passages("lighthouse", in: nil, any: true, limit: 5)) ?? []).count == 1
    }

    let center = AskCenter.shared(for: library)
    let script = AskScript(.reply("Forty thousand [M1.T1]."))
    center.environment = AskEnvironment(state: { .ready(.anthropic, model: "claude-sonnet-5") },
                                        answerer: { _, _ in script }, pause: { _ in })
    center.libraryStore = AskStore(url: state.appendingPathComponent("library.json"), privately: true)
    let thread = center.libraryThread()
    thread.ask("What is the heron budget for the lighthouse repair?")
    try await eventually { if case .confirming = thread.phase { true } else { false } }
    guard case .confirming(let disclosure) = thread.phase else { return }
    #expect(disclosure.searched == 48 && disclosure.sources.map(\.folder) == [try #require(needle).lastPathComponent])
    thread.confirm()
    try await eventually { thread.chat.exchanges.count == 1 }
    #expect(script.sent.count == 1 && script.everything.contains("forty thousand") && !script.everything.contains("catering"))
    #expect(thread.chat.exchanges[0].citations == [.init(meeting: 1, turn: 1, start_ms: 2_000)])
}
