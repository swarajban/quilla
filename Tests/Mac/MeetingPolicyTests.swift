import Foundation
import Synchronization
import Testing
@testable import quill

private struct Folders {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// A finished meeting whose meta.json holds exactly `pins` beside the basics.
    func meeting(_ name: String, _ pins: String = "") throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let meta = #"{"started":"2026-08-06T14:30:00Z","duration_seconds":60,"files":{"mic":"mic.caf","system":"system.caf"}\#(pins.isEmpty ? "" : "," + pins)}"#
        try Data(meta.utf8).write(to: dir.appendingPathComponent("meta.json"))
        for file in ["mic.caf", "system.caf"] { try Data("synthetic".utf8).write(to: dir.appendingPathComponent(file)) }
        return dir
    }
}

private final class Calls: Sendable {
    private let files = Mutex([String]())
    var list: [String] { files.withLock { $0 } }
    func add(_ file: String) { files.withLock { $0.append(file) } }
}

private struct CountingEngine: TranscriptionEngine {
    let name: String
    let model = "synthetic"
    let calls: Calls

    func prepare() {}
    func release() {}
    func transcribe(_ audio: URL, diarize: Bool) -> [TranscriptSegment] {
        calls.add(audio.lastPathComponent)
        return [.init(start: 0, end: 0.3, text: "synthetic", voice: nil)]
    }
}

private func worker(_ policy: TranscriptionPolicy, calls: Calls) -> TranscriptionCoordinator {
    TranscriptionCoordinator(
        library: LibrarySync(config: { .disabled }, tracking: .ledger) { _ in 204 }, notesDir: { nil },
        summaryDestination: { .xai },
        engines: .init(policy: { policy }, make: { CountingEngine(name: $0.rawValue, calls: calls) }),
        generateSummary: { _, _, _ in throw URLError(.timedOut) })
}

@Test func pinsAreFollowedExactlyAndAnythingUnreadableRefuses() throws {
    let fixture = Folders()
    defer { fixture.remove() }
    typealias Decision = MeetingPolicy.Decision
    func decide(_ kind: MeetingPolicy.Kind, _ dir: URL, _ provider: String) -> Decision {
        MeetingPolicy.decide(kind, for: dir, provider: provider)
    }

    let pinned = try fixture.meeting("pinned", #""transcription_policy":"xai","summary_destination":"anthropic""#)
    #expect(decide(.audio, pinned, "xai") == .allowed(pinned: true))
    #expect(decide(.audio, pinned, "parakeet") == .refused(.pinned(to: "xai")))
    #expect(decide(.text, pinned, "anthropic") == .allowed(pinned: true))
    #expect(decide(.text, pinned, "xai") == .refused(.pinned(to: "anthropic")))

    // Record-only and summaries-off refuse whatever is asked, with or without consent on file.
    let quiet = try fixture.meeting("record-only", #""transcription_policy":"recordOnly","summary_destination":"xai""#)
    let unsummarized = try fixture.meeting("no-summary", #""transcription_policy":"parakeet","summary_destination":"disabled""#)
    try Data(#"{"audio":{"xai":"2026-01-01T00:00:00Z"},"text":{"xai":"2026-01-01T00:00:00Z"}}"#.utf8)
        .write(to: quiet.appendingPathComponent(MeetingPolicy.consentFile))
    try Data(#"{"text":{"xai":"2026-01-01T00:00:00Z"}}"#.utf8).write(to: unsummarized.appendingPathComponent(MeetingPolicy.consentFile))
    for kind in MeetingPolicy.Kind.allCases {
        #expect(decide(kind, quiet, "xai") == .refused(.recordOnly))
    }
    #expect(decide(.text, unsummarized, "xai") == .refused(.summariesOff))
    #expect(decide(.audio, unsummarized, "parakeet") == .allowed(pinned: true))

    // A pin that is present but null, not a string or unknown is not "unpinned".
    for (index, pins) in [#""transcription_policy":null"#, #""transcription_policy":7"#, #""transcription_policy":"XAI""#,
                          #""transcription_policy":["xai"]"#, #""transcription_policy":"""#].enumerated() {
        let dir = try fixture.meeting("bad-audio-\(index)", pins)
        for kind in MeetingPolicy.Kind.allCases { #expect(decide(kind, dir, "xai") == .refused(.unreadable)) }
    }
    for (index, pins) in [#""summary_destination":null"#, #""summary_destination":false"#, #""summary_destination":"openai""#].enumerated() {
        let dir = try fixture.meeting("bad-text-\(index)", pins)
        #expect(decide(.text, dir, "xai") == .refused(.unreadable))
        // Its audio has no pin at all: that still needs consent, not a refusal.
        #expect(decide(.audio, dir, "xai") == .needsConsent(.init(dir: dir, kind: .audio, provider: "xai")))
    }
    let missing = fixture.root.appendingPathComponent("missing", isDirectory: true)
    #expect(decide(.audio, missing, "xai") == .refused(.unreadable))
    #expect(MeetingPolicy.Refusal.pinned(to: "anthropic").errorDescription?.contains("Anthropic") == true)
}

@Test func unpinnedMeetingsNeedConsentPerKindAndProvider() throws {
    let fixture = Folders()
    defer { fixture.remove() }
    let legacy = try fixture.meeting("legacy")
    let audio = MeetingPolicy.Ask(dir: legacy, kind: .audio, provider: "xai")
    let text = MeetingPolicy.Ask(dir: legacy, kind: .text, provider: "anthropic")
    #expect(MeetingPolicy.decide(.audio, for: legacy, provider: "xai") == .needsConsent(audio))
    #expect(MeetingPolicy.decide(.text, for: legacy, provider: "anthropic") == .needsConsent(text))
    #expect(audio.message.contains("xAI") && audio.message.contains("audio"))
    #expect(text.message.contains("Anthropic") && text.message.contains("transcript"))
    #expect(MeetingPolicy.Ask(dir: legacy, kind: .audio, provider: "parakeet").message.contains("Nothing is sent"))
    #expect(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent(MeetingPolicy.consentFile).path))

    try MeetingPolicy.grant(audio)
    #expect(MeetingPolicy.decide(.audio, for: legacy, provider: "xai") == .allowed(pinned: false))
    // Consent for one kind and provider is not consent for another.
    #expect(MeetingPolicy.decide(.audio, for: legacy, provider: "parakeet")
        == .needsConsent(.init(dir: legacy, kind: .audio, provider: "parakeet")))
    #expect(MeetingPolicy.decide(.text, for: legacy, provider: "xai") == .needsConsent(.init(dir: legacy, kind: .text, provider: "xai")))
    try MeetingPolicy.grant(text)
    let first = try Data(contentsOf: legacy.appendingPathComponent(MeetingPolicy.consentFile))
    try MeetingPolicy.grant(audio)
    #expect(try Data(contentsOf: legacy.appendingPathComponent(MeetingPolicy.consentFile)) == first)
    let stored = try #require(try JSONSerialization.jsonObject(with: first) as? [String: [String: String]])
    #expect(Set(stored.keys) == ["audio", "text"] && stored["audio"]?.keys.sorted() == ["xai"] && stored["text"]?.keys.sorted() == ["anthropic"])
    #expect(MeetingPolicy.decide(.text, for: legacy, provider: "anthropic") == .allowed(pinned: false))
    #expect(MeetingPolicy.decide(.text, for: legacy, provider: "xai").isAllowed == false)

    // An older build that began a batch with one engine keeps that audio with it.
    let started = try fixture.meeting("half-done")
    try Data(#"{"engine":"parakeet","results":{}}"#.utf8).write(to: started.appendingPathComponent("transcript.partial.json"))
    #expect(MeetingPolicy.decide(.audio, for: started, provider: "xai") == .refused(.pinned(to: "parakeet")))
    #expect(MeetingPolicy.decide(.audio, for: started, provider: "parakeet")
        == .needsConsent(.init(dir: started, kind: .audio, provider: "parakeet")))

    // A consent file that is not a plain small file counts for nothing.
    let linked = try fixture.meeting("linked")
    try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(MeetingPolicy.consentFile),
                                               withDestinationURL: legacy.appendingPathComponent(MeetingPolicy.consentFile))
    #expect(!MeetingPolicy.decide(.audio, for: linked, provider: "xai").isAllowed)
}

@Test func theMeetingBeingRecordedIsNeverACandidateAndARecoveredOneIsNeverAutomatic() async throws {
    let fixture = Folders()
    defer { fixture.remove() }
    let calls = Calls()

    // Recording right now: looks like an interrupted first leg on disk.
    let live = try RecordingSession(root: fixture.root, name: "Live", policy: .xai, summary: .xai, sync: .disabled)
    try Data("partial".utf8).write(to: live.dir.appendingPathComponent("mic.caf"))
    #expect(MeetingPolicy.decide(.audio, for: live.dir, provider: "xai") == .refused(.recording))
    #expect(MeetingPolicy.decide(.text, for: live.dir, provider: "xai", libraryWide: true) == .refused(.recording))
    #expect(MeetingRecovery.candidate(live.dir) == nil && MeetingRecovery.candidates(in: fixture.root).isEmpty)
    #expect(throws: MeetingRecovery.Failure.recording) { try MeetingRecovery.rebuild(live.dir) }
    #expect(MeetingWork.state(of: live.dir, policy: .xai) == .interrupted)
    await #expect(throws: MeetingWork.Refused.self) { try await worker(.xai, calls: calls).request(.transcribe, for: live.dir) }
    // Its stop still commits the real metadata, pins included.
    try #require(live.stop(destination: nil))
    #expect(try SessionMeta.read(from: live.dir).policy == .xai)
    #expect(MeetingPolicy.decide(.audio, for: live.dir, provider: "xai") == .allowed(pinned: true))

    // A capture that crashed, recorded for on-device transcription, then
    // recovered without a transcript.
    let crashed = try RecordingSession(root: fixture.root, name: "Crashed", policy: .parakeet, summary: .disabled,
                                       sync: .disabled).dir
    try Data("partial".utf8).write(to: crashed.appendingPathComponent("mic.caf"))
    #expect(WorkLedger.entry(for: crashed)?.steps == [.transcript])
    #expect(MeetingPolicy.decide(.audio, for: crashed, provider: "parakeet") == .refused(.interrupted))
    try MeetingRecovery.rebuild(crashed, liveTranscript: false) { _ in 30 }
    #expect(WorkLedger.entry(for: crashed) == nil)
    // No launch sends it anywhere, whichever engine is configured now.
    for policy in [TranscriptionPolicy.xai, .parakeet, .recordOnly] {
        let relaunched = worker(policy, calls: calls)
        await relaunched.resumePending(root: fixture.root)
        for _ in 0..<200 where relaunched.isProcessing { try await Task.sleep(for: .milliseconds(10)) }
    }
    // (The finished "Live" meeting above is this install's own pinned work.)
    #expect(calls.list == ["mic.caf"])
    #expect(!FileManager.default.fileExists(atPath: crashed.appendingPathComponent("transcript.json").path))
    let ask = MeetingPolicy.Ask(dir: crashed, kind: .audio, provider: "xai")
    #expect(MeetingWork.state(of: crashed, policy: .xai) == .untranscribed(.consent(ask)))

    // Even with a stale ledger entry for it, an unpinned meeting waits for consent.
    WorkLedger.begin(.transcript, for: crashed, revision: try SessionMeta.read(from: crashed).revision)
    let again = worker(.xai, calls: calls)
    await again.resumePending(root: fixture.root)
    for _ in 0..<200 where again.isProcessing { try await Task.sleep(for: .milliseconds(10)) }
    #expect(calls.list == ["mic.caf"])
    // Confirmed: now, and after a crash mid-way, it may finish with that engine only.
    try MeetingPolicy.grant(ask)
    let other = worker(.parakeet, calls: calls)
    await other.resumePending(root: fixture.root)
    for _ in 0..<200 where other.isProcessing { try await Task.sleep(for: .milliseconds(10)) }
    #expect(calls.list == ["mic.caf"])
    let confirmed = worker(.xai, calls: calls)
    await confirmed.resumePending(root: fixture.root)
    for _ in 0..<200 where confirmed.isProcessing { try await Task.sleep(for: .milliseconds(10)) }
    #expect(calls.list == ["mic.caf", "mic.caf"])
    #expect(try Transcript.read(crashed).segments.count == 1)
}

@Test func olderMeetingsJoinLibraryWideTextOnlyForTheOneProviderAgreedTo() throws {
    let fixture = Folders()
    defer { fixture.remove() }
    let legacy = try fixture.meeting("legacy")
    let pinned = try fixture.meeting("pinned", #""transcription_policy":"xai","summary_destination":"anthropic""#)
    let before = MeetingPolicy.olderMeetingsProvider
    defer { MeetingPolicy.olderMeetingsProvider = before }

    MeetingPolicy.olderMeetingsProvider = nil
    #expect(!MeetingPolicy.decide(.text, for: legacy, provider: "xai", libraryWide: true).isAllowed)
    MeetingPolicy.olderMeetingsProvider = "xai"
    #expect(MeetingPolicy.decide(.text, for: legacy, provider: "xai", libraryWide: true) == .allowed(pinned: false))
    // Only library-wide, only for that provider, only text, and never past a pin.
    #expect(!MeetingPolicy.decide(.text, for: legacy, provider: "xai").isAllowed)
    #expect(!MeetingPolicy.decide(.text, for: legacy, provider: "anthropic", libraryWide: true).isAllowed)
    #expect(!MeetingPolicy.decide(.audio, for: legacy, provider: "xai", libraryWide: true).isAllowed)
    #expect(MeetingPolicy.decide(.text, for: pinned, provider: "xai", libraryWide: true) == .refused(.pinned(to: "anthropic")))
}

@Test func consentForOneEngineDoesNotCarryAMeetingToAnotherWhileItWaits() async throws {
    let fixture = Folders()
    defer { fixture.remove() }
    let legacy = try fixture.meeting("legacy")
    try MeetingPolicy.grant(.init(dir: legacy, kind: .audio, provider: "parakeet"))
    let calls = Calls()
    // Settings change between the request and the moment the queue reaches it.
    let asked = Calls()
    let worker = TranscriptionCoordinator(
        library: LibrarySync(config: { .disabled }) { _ in 204 }, notesDir: { nil }, summaryDestination: { .disabled },
        engines: .init(policy: {
            asked.add("policy")
            return asked.list.count == 1 ? .parakeet : .xai
        }, make: { CountingEngine(name: $0.rawValue, calls: calls) }),
        generateSummary: { _, _, _ in throw URLError(.timedOut) })
    try await worker.request(.transcribe, for: legacy)
    for _ in 0..<200 where worker.isProcessing { try await Task.sleep(for: .milliseconds(10)) }
    #expect(asked.list.count >= 2 && calls.list.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent("transcript.json").path))
    // Called directly, the pipeline refuses the unconfirmed engine too.
    #expect(try await !worker.transcribe(legacy, policy: .xai, using: CountingEngine(name: "xai", calls: calls)))
    #expect(try await worker.transcribe(legacy, policy: .parakeet, using: CountingEngine(name: "parakeet", calls: calls)))
    #expect(calls.list == ["mic.caf", "system.caf"])

    // A damaged entry is not consent, and confirming repairs it.
    let damaged = try fixture.meeting("damaged")
    try Data(#"{"audio":{"xai":true}}"#.utf8).write(to: damaged.appendingPathComponent(MeetingPolicy.consentFile))
    let ask = MeetingPolicy.Ask(dir: damaged, kind: .audio, provider: "xai")
    #expect(MeetingPolicy.decide(.audio, for: damaged, provider: "xai") == .needsConsent(ask))
    try MeetingPolicy.grant(ask)
    #expect(MeetingPolicy.decide(.audio, for: damaged, provider: "xai") == .allowed(pinned: false))
}

@Test func aFinishedSessionCannotUnregisterANewerOneInTheSameFolder() throws {
    let fixture = Folders()
    defer { fixture.remove() }
    var first: RecordingSession? = try RecordingSession(root: fixture.root, name: "Weekly", policy: .xai, summary: .disabled, sync: .disabled)
    let dir = try #require(first?.dir)
    try #require(first?.stop(destination: nil) == true)
    #expect(!ActiveCaptures.contains(dir))
    // Resumed while the stopped session object is still around.
    let second = try RecordingSession(resumeInto: dir, policy: .xai, summary: .disabled, sync: .disabled)
    #expect(ActiveCaptures.contains(dir))
    first = nil
    #expect(ActiveCaptures.contains(dir))
    #expect(MeetingPolicy.decide(.audio, for: dir, provider: "xai") == .refused(.recording))
    try #require(second.stop(destination: nil))
    #expect(!ActiveCaptures.contains(dir))
    // A session that never stops still lets go when it is released.
    var abandoned: RecordingSession? = try RecordingSession(root: fixture.root, name: "Abandoned", policy: .xai, summary: .disabled, sync: .disabled)
    let other = try #require(abandoned?.dir)
    #expect(ActiveCaptures.contains(other))
    abandoned = nil
    #expect(!ActiveCaptures.contains(other))
}
