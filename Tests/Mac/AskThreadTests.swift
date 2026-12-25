import Foundation
import Testing
@testable import quill

/// A provider that plays back scripted answers and records exactly what it
/// was sent, so tests can prove what did and did not leave.
final class AskScript: AskAnswering, @unchecked Sendable {
    enum Step {
        case reply(String, truncated: Bool = false)
        case fail(AskError, after: String = "")
        /// Stay open until the test sends text or ends the stream.
        case hold
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var packets = [AskPacket]()
    private var held: AsyncThrowingStream<AskEvent, Error>.Continuation?

    init(_ steps: Step...) { self.steps = steps }

    var sent: [AskPacket] { lock.withLock { packets } }
    /// Everything the provider was ever given, as one string.
    var everything: String { sent.map { $0.system + $0.messages.map(\.text).joined(separator: "\n") }.joined(separator: "\n") }

    func answer(_ packet: AskPacket) -> AsyncThrowingStream<AskEvent, Error> {
        let step = lock.withLock {
            packets.append(packet)
            return steps.isEmpty ? Step.reply("") : steps.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            switch step {
            case .reply(let text, let truncated):
                let middle = text.index(text.startIndex, offsetBy: text.count / 2)
                for part in [text[..<middle], text[middle...]] where !part.isEmpty { continuation.yield(.text(String(part))) }
                continuation.yield(.finished(truncated: truncated))
                continuation.finish()
            case .fail(let error, let after):
                if !after.isEmpty { continuation.yield(.text(after)) }
                continuation.finish(throwing: error)
            case .hold:
                lock.withLock { held = continuation }
            }
        }
    }

    func send(_ text: String) { _ = lock.withLock { held }?.yield(.text(text)) }

    /// Add a step once the test knows what the answer should cite.
    func then(_ step: Step) { lock.withLock { steps.append(step) } }
}

/// Settings a test can change while a conversation is open.
final class AskSettings: @unchecked Sendable {
    private let lock = NSLock()
    private var value = AskProviderState.ready(.anthropic, model: "claude-test")
    var state: AskProviderState {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

extension AskSettings {
    /// A lock-protected list a test's stand-ins can append to.
    final class Words: @unchecked Sendable {
        private let lock = NSLock()
        private var values = [String]()
        var all: [String] { lock.withLock { values } }
        func add(_ value: String) { lock.withLock { values.append(value) } }
    }
}

@MainActor private func eventually(_ ready: () -> Bool) async throws {
    for _ in 0..<400 {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(ready())
}

@MainActor private func thread(_ scope: any AskScope, _ script: AskScript,
                               state: AskProviderState = .ready(.anthropic, model: "claude-test")) -> AskThread {
    AskThread(scope: scope, environment: AskEnvironment(state: { state }, answerer: { _, _ in script }, pause: { _ in }))
}

private func scope(_ dir: URL) -> AskMeetingScope {
    AskMeetingScope(dir: dir, title: "Courtyard pilot", started: Date(timeIntervalSince1970: 1_780_000_000))
}

@MainActor struct AskThreadTests {
    @Test func answersWithCitationsAndSavesTheConversation() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("pilot", summaryText: "Three nights in June.")
        let script = AskScript(.reply("The first two rows are held [T4]. Invented [T77]. ![x](https://example.invalid/p.png)"),
                               .reply("At dusk [T5]."))
        let ask = thread(scope(dir), script)
        #expect(ask.access == .allowed(pinned: true) && ask.chat.exchanges.isEmpty)
        ask.draft = "  What about seating?  "
        ask.ask()
        #expect(ask.draft.isEmpty && ask.pending?.question == "What about seating?" && ask.busy)
        try await eventually { ask.phase == .idle && ask.pending == nil }
        let exchange = try #require(ask.chat.exchanges.first)
        #expect(exchange.question == "What about seating?")
        #expect(exchange.answer == "The first two rows are held [T4]. Invented [T77]. x")
        #expect(exchange.citations == [.init(turn: 4, start_ms: 41_000)])
        #expect(exchange.provider == "anthropic" && exchange.model == "claude-test" && !exchange.stopped && exchange.partial == nil)
        #expect(AskStore.meeting(dir).read() == ask.chat && !ask.unsaved)
        // The packet held this meeting's text and the question, and nothing was sent twice.
        #expect(script.sent.count == 1 && script.sent[0].messages.last?.text.contains("[T4 0:41 Me]") == true)
        #expect(script.sent[0].messages.last?.text.contains("Three nights in June.") == true)
        // A follow-up carries the earlier exchange.
        ask.ask("And timing?")
        try await eventually { ask.chat.exchanges.count == 2 }
        #expect(script.sent[1].messages.map(\.role) == [.user, .assistant, .user])
        #expect(script.sent[1].messages[0].text == "What about seating?")
        // A new thread on the same folder picks the conversation up.
        #expect(thread(scope(dir), AskScript()).chat.exchanges.map(\.question) == ["What about seating?", "And timing?"])
        // Clearing removes chat.json and leaves the folder as it was.
        ask.clear()
        #expect(ask.chat.exchanges.isEmpty && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.json").path))
    }

    @Test(arguments: [
        ("recordOnly", "disabled", "transcription off"),
        ("xai", "disabled", "summaries off"),
        ("xai", "xai", "recorded for xAI"),
        ("xai", "mystery", "can’t read this meeting’s recording settings"),
    ])
    func neverSendsAMeetingItsPolicyForbids(transcription: String, summary: String, explanation: String) async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("private", transcription: transcription, summary: summary, summaryText: "Secret plan.")
        let script = AskScript(.reply("should never be asked"))
        let ask = thread(scope(dir), script)
        guard case .refused = ask.access else { Issue.record("expected a refusal"); return }
        ask.allow()
        ask.ask("What was said?")
        try await eventually { ask.phase == .idle && ask.pending == nil }
        #expect(script.sent.isEmpty)
        #expect(ask.notice?.contains(explanation) == true && ask.draft == "What was said?")
        #expect(ask.chat.isBlank && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.json").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(MeetingPolicy.consentFile).path))
    }

    @Test func olderMeetingsNeedTheUsersSayOncePerProvider() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("legacy", transcription: nil, summary: nil)
        let script = AskScript(.reply("Held [T4]."))
        let ask = thread(scope(dir), script)
        guard case .needsConsent = ask.access else { Issue.record("expected to need consent"); return }
        ask.ask("Seating?")
        try await eventually { ask.phase == .idle && ask.pending == nil }
        #expect(script.sent.isEmpty && ask.notice != nil)
        ask.allow()
        #expect(ask.access == .allowed(pinned: false) && MeetingPolicy.consented(.text, for: dir, provider: "anthropic"))
        #expect(!MeetingPolicy.consented(.text, for: dir, provider: "xai") && !MeetingPolicy.consented(.audio, for: dir, provider: "anthropic"))
        ask.ask("Seating?")
        try await eventually { ask.chat.exchanges.count == 1 }
        #expect(script.sent.count == 1)
        // The consent was for Anthropic; switching Settings to xAI asks again.
        let other = AskScript(.reply("no"))
        let moved = thread(scope(dir), other, state: .ready(.xai, model: "grok-test"))
        #expect(moved.access == .needsConsent(.init(dir: dir, kind: .text, provider: "xai")))
        moved.ask("Seating?")
        try await eventually { moved.phase == .idle && moved.pending == nil }
        #expect(other.sent.isEmpty)
        // Clearing the conversation removes chat.json; the consent is MeetingPolicy's and stays.
        ask.clear()
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.json").path))
        #expect(ask.access == .allowed(pinned: false))
    }

    @Test(arguments: [AskProviderState.off, .missingKey(.anthropic)])
    func needsAConfiguredProvider(state: AskProviderState) async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let script = AskScript(.reply("no"))
        let ask = thread(scope(try folder.meeting("pilot")), script, state: state)
        ask.ask("Seating?")
        try await eventually { !ask.busy }
        #expect(script.sent.isEmpty && ask.chat.exchanges.isEmpty)
        #expect(ask.phase == .failed(state == .off ? .off : .missingKey(.anthropic)))
        ask.stop()
        #expect(ask.phase == .idle && ask.draft == "Seating?" && ask.pending == nil)
    }

    @Test func aKeyThatDisappearsIsReportedNotSent() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let ask = AskThread(scope: scope(try folder.meeting("pilot")), environment: AskEnvironment(
            state: { .ready(.xai, model: "grok-test") }, answerer: { _, _ in nil }))
        // Pinned to Anthropic, Settings on xAI: blocked before the key is even looked up.
        ask.ask("Seating?")
        try await eventually { ask.phase == .idle && ask.pending == nil }
        #expect(ask.notice?.contains("Anthropic") == true)
        let pinned = AskThread(scope: scope(try folder.meeting("xai", summary: "xai")), environment: AskEnvironment(
            state: { .ready(.xai, model: "grok-test") }, answerer: { _, _ in nil }))
        pinned.ask("Seating?")
        try await eventually { pinned.phase == .failed(.missingKey(.xai)) }
    }

    @Test func stoppingKeepsWhatArrivedAndSendsNothingMore() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("pilot")
        let script = AskScript(.hold, .hold)
        let ask = thread(scope(dir), script)
        ask.ask("Seating?")
        try await eventually { ask.phase == .answering && script.sent.count == 1 }
        script.send("The first two rows [T4]")
        try await eventually { ask.pending?.answer == "The first two rows [T4]" }
        ask.stop()
        #expect(ask.phase == .idle && ask.pending == nil)
        let exchange = try #require(ask.chat.exchanges.first)
        #expect(exchange.stopped && exchange.answer == "The first two rows [T4]" && exchange.citations.map(\.turn) == [4])
        script.send(" and more")
        try await Task.sleep(for: .milliseconds(30))
        #expect(ask.chat.exchanges.count == 1 && ask.chat.exchanges[0].answer == "The first two rows [T4]")
        // Stopping before any text puts the question back in the composer and saves nothing new.
        ask.ask("Timing?")
        try await eventually { ask.phase == .answering && script.sent.count == 2 }
        ask.stop()
        #expect(ask.draft == "Timing?" && ask.chat.exchanges.count == 1 && ask.pending == nil)
        #expect(AskStore.meeting(dir).read().exchanges.count == 1)
    }

    @Test func retriesTransientFailuresOnlyBeforeAnyTextIsShown() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("pilot")
        let script = AskScript(.fail(.http(529, "overloaded")), .fail(.interrupted), .reply("Held [T4]."))
        let ask = thread(scope(dir), script)
        ask.ask("Seating?")
        try await eventually { ask.chat.exchanges.count == 1 }
        #expect(script.sent.count == 3 && ask.chat.exchanges[0].answer == "Held [T4].")

        // Three transient failures in a row: give up and offer Retry.
        let stubborn = AskScript(.fail(.http(503, "")), .fail(.http(503, "")), .fail(.http(503, "")), .reply("Finally [T5]."))
        let second = thread(scope(try folder.meeting("second")), stubborn)
        second.ask("Timing?")
        try await eventually { second.phase == .failed(.http(503, "")) }
        #expect(stubborn.sent.count == 3 && second.pending?.question == "Timing?" && second.chat.exchanges.isEmpty)
        second.retry()
        try await eventually { second.chat.exchanges.count == 1 }
        #expect(stubborn.sent.count == 4 && second.chat.exchanges[0].answer == "Finally [T5].")

        // A rejected key is not retried.
        let rejected = AskScript(.fail(.http(401, "invalid key")), .reply("no"))
        let third = thread(scope(try folder.meeting("third")), rejected)
        third.ask("Seating?")
        try await eventually { third.phase == .failed(.http(401, "invalid key")) }
        #expect(rejected.sent.count == 1)

        // A failure after text has been shown is not silently replaced.
        let midway = AskScript(.fail(.interrupted, after: "The first"), .reply("no"))
        let fourth = thread(scope(try folder.meeting("fourth")), midway)
        fourth.ask("Seating?")
        try await eventually { fourth.phase == .failed(.interrupted) }
        #expect(midway.sent.count == 1 && fourth.pending?.answer == "The first" && fourth.chat.exchanges.isEmpty)
    }

    @Test func anEmptyAnswerIsAFailureAndTruncationIsRecorded() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let ask = thread(scope(try folder.meeting("pilot")), AskScript(.reply("  "), .reply("Cut off [T2]", truncated: true)))
        ask.ask("Seating?")
        try await eventually { ask.phase == .failed(.empty) }
        #expect(ask.chat.exchanges.isEmpty)
        ask.retry()
        try await eventually { ask.chat.exchanges.count == 1 }
        #expect(ask.chat.exchanges[0].truncated)
    }

    @Test func longMeetingsRecordThatOnlyPartWasSent() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("long", turns: AskFolder.long(9_000, needle: 4_321))
        let script = AskScript(.reply("Forty thousand [T4322]."))
        let ask = thread(scope(dir), script)
        ask.ask("What is the heron budget for the lighthouse?")
        try await eventually { ask.chat.exchanges.count == 1 }
        let exchange = ask.chat.exchanges[0]
        #expect(exchange.citations == [.init(turn: 4_322, start_ms: 4_321 * 9_000)])
        #expect(exchange.partial?.last == 9_000 && (exchange.partial?.first ?? 0) < 9_000)
        #expect(script.sent[0].size <= AskBudget.meeting)
    }

    @Test func anUnpinnedMeetingsAnswersStayWithTheProviderThatWroteThem() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("legacy", transcription: nil, summary: nil)
        let first = AskScript(.reply("Anthropic said rows are held [T4]."))
        let ask = thread(scope(dir), first)
        ask.allow()
        ask.ask("Seating?")
        try await eventually { ask.chat.exchanges.count == 1 }
        let second = AskScript(.reply("At dusk [T5]."))
        let moved = thread(scope(dir), second, state: .ready(.xai, model: "grok-test"))
        moved.allow()
        moved.ask("Timing?")
        try await eventually { moved.chat.exchanges.count == 2 }
        #expect(second.sent.count == 1 && second.sent[0].messages.count == 1)
        #expect(!second.everything.contains("Anthropic said"))
    }

    @Test func aConversationItCannotReadIsNeverWrittenOver() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("pilot")
        let newer = Data(#"{"version":2,"exchanges":[{"question":"Q","shape":"new"}]}"#.utf8)
        try newer.write(to: dir.appendingPathComponent("chat.json"))
        let ask = thread(scope(dir), AskScript(.reply("Held [T4].")))
        #expect(ask.unsaved && ask.chat.exchanges.isEmpty)
        ask.ask("Seating?")
        try await eventually { ask.chat.exchanges.count == 1 }
        ask.clear()
        #expect(try Data(contentsOf: dir.appendingPathComponent("chat.json")) == newer && ask.unsaved)
        // A browse-only launch keeps conversations in memory and writes nothing.
        let other = try folder.meeting("browse")
        let browsing = AskThread(scope: scope(other), environment: AskEnvironment(
            state: { .ready(.anthropic, model: "claude-test") }, answerer: { _, _ in AskScript(.reply("Held [T4].")) },
            pause: { _ in }, writable: { false }))
        browsing.ask("Seating?")
        try await eventually { browsing.chat.exchanges.count == 1 }
        #expect(browsing.unsaved && !FileManager.default.fileExists(atPath: other.appendingPathComponent("chat.json").path))
    }

    @Test func nothingToAskAboutSendsNothing() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let script = AskScript(.reply("no"))
        let ask = thread(scope(try folder.meeting("empty", turns: nil)), script)
        ask.ask("Anything?")
        try await eventually { ask.phase == .idle && ask.pending == nil }
        #expect(script.sent.isEmpty && ask.notice?.contains("no transcript") == true)
    }
}

@MainActor struct AskLibraryTests {
    private func library(_ folder: AskFolder, _ dirs: [URL], now: Date = Date(timeIntervalSince1970: 1_780_000_000)) -> AskLibraryScope {
        let entries = dirs.enumerated().map { index, dir in
            AskLibraryScope.Entry(dir: dir, title: "Shown \(dir.lastPathComponent)", promptTitle: "Prompt \(dir.lastPathComponent)",
                                  started: now.addingTimeInterval(-Double(index) * 86_400))
        }
        var scope = AskLibraryScope(store: AskStore(url: folder.root.appendingPathComponent("state/library.json"), privately: true),
                                    entries: { entries }, now: { now })
        // Each test keeps its own "include older meetings" consent instead of the process-wide default.
        let older = AskSettings.Words()
        scope.older = { older.all.last.flatMap { $0.isEmpty ? nil : $0 } }
        scope.setOlder = { older.add($0 ?? "") }
        return scope
    }

    private static let secret: [Transcript.Segment] = [
        .init(speaker: "me", start_ms: 1_000, end_ms: 2_000, text: "The heron budget is confidential: walrus ninety."),
    ]

    @Test func statesWhatWillBeSentAndWaitsForTheFirstConfirmation() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dirs = [
            try folder.meeting("lighthouse", turns: AskFolder.long(40, needle: 7)),
            try folder.meeting("courtyard", summaryText: "Open-air film nights."),
            try folder.meeting("off-record", transcription: "recordOnly", summary: "disabled", turns: Self.secret),
            try folder.meeting("no-summaries", summary: "disabled", turns: Self.secret),
            try folder.meeting("other-provider", summary: "xai", turns: Self.secret),
            try folder.meeting("older", transcription: nil, summary: nil, turns: Self.secret),
        ]
        let script = AskScript(.reply("Forty thousand, approved by Marisol [M1.T8]. Also [M9.T1]."), .reply("Eighty [M2.T2]."))
        let ask = thread(library(folder, dirs), script)
        ask.ask("What is the heron budget for the lighthouse repair?")
        try await eventually { if case .confirming = ask.phase { true } else { false } }
        guard case .confirming(let disclosure) = ask.phase else { return }
        #expect(script.sent.isEmpty)
        #expect(disclosure.searched == 2 && disclosure.older == 1)
        #expect(disclosure.excluded == ["recorded with transcription off": 1, "recorded with summaries off": 1, "recorded for xAI": 1])
        #expect(disclosure.sources == [.init(number: 1, folder: "lighthouse", title: "Shown lighthouse")])
        #expect(disclosure.exclusions == "1 recorded for xAI, 1 recorded with summaries off, 1 recorded with transcription off")
        #expect(disclosure.headline(provider: .anthropic) == "Excerpts from 1 meeting will be sent to Anthropic.")
        #expect(disclosure.detail == "Searched 2 meetings on this Mac. Left out: \(disclosure.exclusions). 1 older meeting recorded before Quilla saved a text policy is not searched.")
        ask.ask("another")
        #expect(script.sent.isEmpty)
        ask.confirm()
        try await eventually { ask.chat.exchanges.count == 1 }
        let exchange = ask.chat.exchanges[0]
        #expect(exchange.citations == [.init(meeting: 1, turn: 8, start_ms: 63_000)])
        #expect(exchange.sources == disclosure.sources && ask.chat.meetings == ["lighthouse"])
        // Only allowed meetings' text ever reached the provider, under the prompt title.
        #expect(script.sent.count == 1 && !script.everything.contains("walrus") && !script.everything.contains("Shown"))
        #expect(script.everything.contains("## M1: Prompt lighthouse"))
        // Later questions in the conversation go straight out and keep the numbering.
        ask.ask("How many chairs fit along the brick wall?")
        try await eventually { ask.chat.exchanges.count == 2 }
        #expect(ask.chat.meetings == ["lighthouse", "courtyard"] && ask.chat.exchanges[1].citations.first?.meeting == 2)
        #expect(!script.everything.contains("walrus"))
        let saved = AskStore(url: folder.root.appendingPathComponent("state/library.json"), privately: true).read()
        #expect(saved == ask.chat)
        // No chat.json appears in any meeting folder.
        for dir in dirs { #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.json").path)) }
    }

    @Test func olderMeetingsJoinOnlyWhenIncluded() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dirs = [try folder.meeting("older", transcription: nil, summary: nil, turns: Self.secret),
                    try folder.meeting("off-record", transcription: "recordOnly", summary: nil, turns: Self.secret)]
        let script = AskScript(.reply("Walrus ninety [M1.T1]."))
        let ask = thread(library(folder, dirs), script)
        ask.ask("What is the heron budget?")
        try await eventually { ask.phase == .idle && ask.pending == nil }
        #expect(script.sent.isEmpty && ask.notice?.contains("Older meetings are left out") == true)
        ask.includesOlder = true
        ask.ask("What is the heron budget?")
        try await eventually { if case .confirming = ask.phase { true } else { false } }
        guard case .confirming(let disclosure) = ask.phase else { return }
        #expect(disclosure.searched == 1 && disclosure.older == 0 && disclosure.excluded == ["recorded with transcription off": 1])
        // Changing his mind while confirming re-prepares, and nothing has been sent.
        ask.includesOlder = false
        try await eventually { ask.phase == .idle && ask.pending == nil }
        #expect(script.sent.isEmpty)
        ask.includesOlder = true
        ask.ask("What is the heron budget?")
        try await eventually { if case .confirming = ask.phase { true } else { false } }
        ask.confirm()
        try await eventually { ask.chat.exchanges.count == 1 }
        #expect(script.sent.count == 1 && script.sent[0].meetings == [1])
    }

    @Test func nothingFromOneProviderFollowsTheUserToAnother() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        func said(_ text: String) -> [Transcript.Segment] {
            [.init(speaker: "me", start_ms: 1_000, end_ms: 2_000, text: "The zebra budget codeword is \(text).")]
        }
        let dirs = [try folder.meeting("for-anthropic", summary: "anthropic", turns: said("ZEBRA-ANTHROPIC")),
                    try folder.meeting("for-xai", summary: "xai", turns: said("ZEBRA-XAI")),
                    try folder.meeting("legacy", transcription: nil, summary: nil, turns: said("ZEBRA-LEGACY")),
                    try folder.meeting("allowed-once", transcription: nil, summary: nil, turns: said("ZEBRA-ALLOWED"))]
        try MeetingPolicy.grant(.init(dir: dirs[3], kind: .text, provider: "anthropic"))
        let scope = library(folder, dirs)
        let first = AskScript(.reply("The codeword is ZEBRA-ANTHROPIC [M1.T1]."))
        let ask = thread(scope, first)
        ask.includesOlder = true
        ask.ask("What is the zebra budget codeword?")
        try await eventually { if case .confirming = ask.phase { true } else { false } }
        ask.confirm()
        try await eventually { ask.chat.exchanges.count == 1 }
        #expect(first.everything.contains("ZEBRA-ANTHROPIC") && first.everything.contains("ZEBRA-LEGACY"))
        #expect(!first.everything.contains("ZEBRA-XAI") && scope.olderMeetings == "anthropic")

        // Settings move to xAI. The saved conversation, the older-meetings choice and the
        // one meeting allowed for Anthropic all stay behind; the user is asked again.
        let second = AskScript(.reply("The codeword is ZEBRA-XAI [M2.T1]."))
        let moved = thread(scope, second, state: .ready(.xai, model: "grok-test"))
        #expect(!moved.includesOlder)
        moved.ask("And the zebra budget codeword now?")
        try await eventually { if case .confirming = moved.phase { true } else { false } }
        guard case .confirming(let disclosure) = moved.phase else { return }
        #expect(second.sent.isEmpty && disclosure.searched == 1 && disclosure.older == 2)
        moved.confirm()
        try await eventually { moved.chat.exchanges.count == 2 }
        #expect(second.sent.count == 1 && second.sent[0].messages.map(\.role) == [.user])
        for marker in ["ZEBRA-ANTHROPIC", "ZEBRA-LEGACY", "ZEBRA-ALLOWED"] { #expect(!second.everything.contains(marker)) }
        #expect(second.everything.contains("ZEBRA-XAI"))
        // Back on Anthropic, only the Anthropic exchange is history, and the single allowed meeting joins without the toggle.
        let chat = moved.chat
        scope.olderMeetings = nil
        #expect(chat.history(for: .anthropic).map(\.question) == ["What is the zebra budget codeword?"])
        #expect(chat.history(for: .xai).map(\.question) == ["And the zebra budget codeword now?"])
        #expect(chat.history(for: .disabled).isEmpty)
        let back = await scope.prepare("zebra budget codeword", chat: chat, provider: .anthropic)
        guard case .send(let packet) = back.outcome else { Issue.record("expected a packet"); return }
        let text = packet.messages.map(\.text).joined()
        #expect(packet.messages.map(\.role) == [.user])
        #expect(text.contains("ZEBRA-ALLOWED") && !text.contains("ZEBRA-LEGACY") && !text.contains("ZEBRA-XAI"))
        #expect(back.disclosure.older == 1)
    }

    @Test func consentRequiresTheProviderShownWhenTheUserAgreed() throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("legacy", transcription: nil, summary: nil)
        let settings = AskSettings()
        let environment = AskEnvironment(state: { settings.state }, answerer: { _, _ in nil })
        let single = AskThread(scope: scope(dir), environment: environment)
        let all = library(folder, [dir])
        let libraryThread = AskThread(scope: all, environment: environment)
        settings.state = .ready(.xai, model: "grok-test")
        single.allow()
        libraryThread.includesOlder = true
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("consent.json").path))
        #expect(all.olderMeetings == nil)
        #expect(single.provider == settings.state && libraryThread.provider == settings.state)
        single.allow()
        libraryThread.includesOlder = true
        #expect(single.access == .allowed(pinned: false))
        #expect(all.olderMeetings == "xai")
    }

    @Test func confirmingAfterSettingsChangeSendsNothingOnTheOldApproval() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let script = AskScript(.reply("no"))
        let settings = AskSettings()
        let ask = AskThread(scope: library(folder, [try folder.meeting("courtyard")]), environment: AskEnvironment(
            state: { settings.state }, answerer: { _, _ in script }, pause: { _ in }))
        ask.ask("brick wall chairs")
        try await eventually { if case .confirming = ask.phase { true } else { false } }
        settings.state = .off
        ask.confirm()
        try await eventually { ask.phase == .failed(.off) }
        #expect(script.sent.isEmpty)
        // A new launch asks for the confirmation again even with a saved conversation.
        settings.state = .ready(.anthropic, model: "claude-test")
        ask.retry()
        try await eventually { if case .confirming = ask.phase { true } else { false } }
        ask.confirm()
        try await eventually { ask.chat.exchanges.count == 1 }
        let relaunched = thread(library(folder, [try folder.meeting("courtyard")]), AskScript(.reply("Eighty [M1.T2].")))
        #expect(relaunched.chat.exchanges.count == 1)
        relaunched.ask("brick wall chairs again")
        try await eventually { if case .confirming = relaunched.phase { true } else { false } }
    }

    @Test func aLargeLibraryReadsOnlyWhatTheIndexShortlists() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        var dirs = [URL]()
        for index in 0..<60 {
            let turns: [Transcript.Segment] = [.init(speaker: "me", start_ms: 1_000, end_ms: 2_000,
                                                     text: "Meeting \(index): the heron budget marker is HERON-\(index).")]
            dirs.append(try folder.meeting("m\(index)", turns: turns))
        }
        dirs.append(try folder.meeting("private", transcription: "recordOnly", summary: "disabled", turns: Self.secret))
        var scope = library(folder, dirs)
        let asked = AskSettings.Words()
        scope.ranked = { words, _ in
            asked.add(words)
            // The index is only a hint: it may name a meeting Ask is not allowed to read.
            return ["private", "m7", "m41", "gone"]
        }
        let prepared = await scope.prepare("What is the heron budget marker?", chat: AskChat(), provider: .anthropic)
        guard case .send(let packet) = prepared.outcome else { Issue.record("expected a packet"); return }
        let text = packet.messages.map(\.text).joined()
        #expect(asked.all == ["heron budget marker"])
        #expect(text.contains("HERON-7.") && text.contains("HERON-41.") && !text.contains("HERON-8.") && !text.contains("walrus"))
        #expect(Set(prepared.disclosure.sources.map(\.folder)) == ["m7", "m41"])
        #expect(prepared.disclosure.searched == 60 && prepared.disclosure.excluded == ["recorded with transcription off": 1])
        scope.ranked = { _, limit in Array(repeating: "private", count: limit) }
        let crowded = await scope.prepare("heron budget marker", chat: AskChat(), provider: .anthropic)
        guard case .send(let fallback) = crowded.outcome else { Issue.record("Excluded hits hid eligible meetings"); return }
        #expect(!fallback.meetings.isEmpty && !fallback.messages.map(\.text).joined().contains("walrus"))
        // No index answer (not built yet): every allowed meeting is read, as in a small library.
        scope.ranked = { _, _ in nil }
        let scanned = await scope.prepare("What is the marker HERON-8?", chat: AskChat(), provider: .anthropic)
        guard case .send(let full) = scanned.outcome else { Issue.record("expected a packet"); return }
        #expect(full.messages.map(\.text).joined().contains("HERON-8."))
        // The index finds nothing: nothing is read or sent.
        scope.ranked = { _, _ in [] }
        let none = await scope.prepare("What is the heron budget marker?", chat: AskChat(), provider: .anthropic)
        if case .nothing(let why) = none.outcome { #expect(why.contains("nothing was sent")) } else { Issue.record("expected nothing") }
        // A small library never consults the index.
        var small = library(folder, Array(dirs.prefix(5)))
        small.ranked = { _, _ in
            asked.add("small")
            return []
        }
        let direct = await small.prepare("What is the heron budget marker?", chat: AskChat(), provider: .anthropic)
        if case .send = direct.outcome {} else { Issue.record("expected a packet") }
        #expect(!asked.all.contains("small"))
    }

    @Test func aQuestionThatMatchesNothingSendsNothing() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let script = AskScript(.reply("no"))
        let ask = thread(library(folder, [try folder.meeting("courtyard")]), script)
        ask.ask("xylophone tuning")
        try await eventually { ask.phase == .idle && ask.pending == nil }
        #expect(script.sent.isEmpty && ask.notice?.contains("nothing was sent") == true && ask.draft == "xylophone tuning")
        // Cancelling a confirmation also sends nothing and returns the question.
        ask.draft = ""
        ask.ask("brick wall chairs")
        try await eventually { if case .confirming = ask.phase { true } else { false } }
        ask.stop()
        #expect(script.sent.isEmpty && ask.phase == .idle && ask.draft == "brick wall chairs")
    }

    @Test func rereadsAMeetingOnlyWhenItChanges() async throws {
        let folder = try AskFolder()
        defer { folder.clean() }
        let dir = try folder.meeting("courtyard")
        let scope = library(folder, [dir])
        let first = await scope.prepare("brick wall chairs", chat: AskChat(), provider: .anthropic)
        guard case .send(let before) = first.outcome else { Issue.record("expected a packet"); return }
        #expect(before.messages[0].text.contains("eighty chairs"))
        var changed = AskFolder.turns
        changed[1] = .init(speaker: "Speaker 1", start_ms: 18_600, end_ms: 28_900, text: "Along the brick wall we fit sixty chairs.")
        try Transcript(engine: "fixture", model: "fixture", created_at: "", segments: changed).write(to: dir)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: dir.appendingPathComponent("transcript.json").path)
        let second = await scope.prepare("brick wall chairs", chat: AskChat(), provider: .anthropic)
        guard case .send(let after) = second.outcome else { Issue.record("expected a packet"); return }
        #expect(after.messages[0].text.contains("sixty chairs") && !after.messages[0].text.contains("eighty chairs"))
    }
}

struct AskPrivacyTests {
    /// Ask must not log: no print, NSLog, os_log, Logger or stderr writes in its sources.
    @Test func askSourcesNeverLog() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/quill/Ask").resolvingSymlinksInPath()
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(files.count >= 9)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for banned in ["print(", "NSLog", "os_log", "Logger(", "standardError", "debugPrint", "dump("] {
                #expect(!text.contains(banned), "\(file.lastPathComponent) uses \(banned)")
            }
            // The only hosts are the two summary providers.
            for host in text.components(separatedBy: "https://").dropFirst().map({ $0.prefix { $0 != "/" && $0 != "\"" } }) {
                #expect(["api.x.ai", "api.anthropic.com"].contains(String(host)), "\(file.lastPathComponent) names \(host)")
            }
        }
    }
}
