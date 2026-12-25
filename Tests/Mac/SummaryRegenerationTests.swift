import Foundation
import Testing
@testable import quill

/// A finished synthetic meeting on disk, shaped like the ones the app records.
private struct RecordedMeeting {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("2026-06-04-1100-harbor-\(UUID().uuidString)")
    let revision: UUID?

    init(policy: String? = "xai", summary: String? = "xai", revision: UUID? = UUID(),
         segments: [Transcript.Segment]? = SummaryFixtures.customer, pin: Any? = nil) throws {
        self.revision = revision
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var meta: [String: Any] = ["started": "2026-06-04T16:00:00Z", "ended": "2026-06-04T16:30:00Z", "duration_seconds": 1800,
                                   "files": ["mic": "mic.caf", "system": "system.caf"]]
        meta["transcription_policy"] = policy
        meta["summary_destination"] = pin ?? summary
        meta["recordingRevision"] = revision?.uuidString
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            .write(to: dir.appendingPathComponent("meta.json"))
        if let segments {
            var transcript = SummaryFixtures.transcript(segments)
            transcript.recordingRevision = revision
            try transcript.write(to: dir)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    func plan(current: SummaryDestination = .xai, key: Bool = true) throws(SummaryRegeneration.Refusal) -> SummaryRegeneration.Plan {
        try SummaryRegeneration.plan(for: dir, current: current, model: { _ in "synthetic-model" }, hasKey: { _ in key })
    }

    func run(_ plan: SummaryRegeneration.Plan, template: SummaryTemplate? = nil, current: SummaryDestination = .xai,
             generate: @escaping @Sendable (SummaryRequest) async throws -> Summarizer.Output) async -> SummaryRun.Result {
        await SummaryRegeneration.run(in: dir, template: template, plan: plan, current: current,
                                      model: { _ in "synthetic-model" }, hasKey: { _ in true }, generate: generate)
    }

    func write(_ text: String) throws {
        try SummaryDocument.write(.init(text: text, provider: "xai", model: "old", title: "Old title"), to: dir, revision: revision)
    }

    var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("summary") || $0.hasPrefix("insights") }.sorted()
    }

    func text(_ name: String) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }
}

struct SummaryRegenerationTests {
    @Test func explicitRequestChecksConsentAndMirrorsOnlyTheConfirmedSummary() async throws {
        let meeting = try RecordedMeeting(summary: nil)
        defer { meeting.remove() }
        let dir = meeting.dir
        let notes = dir.appendingPathComponent("notes")
        let worker = TranscriptionCoordinator(notesDir: { notes }, hasSummaryKey: { _ in true },
                                              summaryDestination: { .xai }) { request in
            .init(text: "## Summary\nNew.", provider: "xai", model: request.model)
        }
        let plan = try SummaryRegeneration.plan(for: dir, current: .xai, hasKey: { _ in true })
        let action = MeetingWork.Action.summarize(template: nil, plan: plan)
        await #expect(throws: MeetingWork.SummaryRefused.self) { try await worker.request(action, for: dir) }
        #expect(meeting.names.isEmpty)
        try MeetingPolicy.grant(try #require(plan.consent))
        try await worker.request(action, for: dir)
        let mirror = notes.appendingPathComponent("quill-summary-\(dir.lastPathComponent).md")
        let mirrored = try String(contentsOf: mirror, encoding: .utf8)
        #expect(mirrored == meeting.text("summary.md") && mirrored.contains("New."))
        #expect(meeting.text("transcribe.log")?.contains("regenerating summary") == true)
        #expect(meeting.text("library-sync.json") == nil && !worker.isProcessing)
        await #expect(throws: MeetingWork.SummaryRefused.self) { try await worker.request(action, for: dir) }
        #expect(meeting.text("summary.previous.md") == nil)
    }

    private func refusal(_ meeting: RecordedMeeting, current: SummaryDestination = .xai, key: Bool = true) -> SummaryRegeneration.Refusal? {
        defer { meeting.remove() }
        do {
            _ = try meeting.plan(current: current, key: key)
            return nil
        } catch {
            return error
        }
    }

    @Test func aMeetingIsOnlyEverSentWhereItsRecordingAllows() throws {
        #expect(refusal(try RecordedMeeting(policy: "recordOnly", summary: "disabled")) == .policy(.recordOnly))
        #expect(refusal(try RecordedMeeting(policy: "recordOnly", summary: "xai")) == .policy(.recordOnly))
        #expect(refusal(try RecordedMeeting(summary: "disabled")) == .policy(.summariesOff))
        #expect(refusal(try RecordedMeeting(summary: "anthropic")) == .policy(.pinned(to: "anthropic")))
        #expect(refusal(try RecordedMeeting(summary: "xai"), current: .anthropic) == .policy(.pinned(to: "xai")))
        // A pin that is there but cannot be read is a pin that cannot be honoured, never "no pin".
        #expect(refusal(try RecordedMeeting(summary: "somewhere-else")) == .policy(.unreadable))
        #expect(refusal(try RecordedMeeting(pin: NSNull())) == .policy(.unreadable))
        #expect(refusal(try RecordedMeeting(pin: 7)) == .policy(.unreadable))
        #expect(refusal(try RecordedMeeting(pin: ["xai"])) == .policy(.unreadable))
        #expect(refusal(try RecordedMeeting(pin: "")) == .policy(.unreadable))
        #expect(refusal(try RecordedMeeting(policy: "parakeet", pin: NSNull())) == .policy(.unreadable))
        #expect(refusal(try RecordedMeeting(policy: "somewhere-else", summary: "xai")) == .policy(.unreadable))

        // Summaries off in Settings: a meeting that could be sent says that; one that never could says why.
        #expect(refusal(try RecordedMeeting(), current: .disabled) == .summariesOff)
        #expect(refusal(try RecordedMeeting(summary: "anthropic"), current: .disabled) == .summariesOff)
        #expect(refusal(try RecordedMeeting(summary: nil, revision: nil), current: .disabled) == .summariesOff)
        #expect(refusal(try RecordedMeeting(summary: "disabled"), current: .disabled) == .policy(.summariesOff))
        #expect(refusal(try RecordedMeeting(policy: "recordOnly", summary: "xai"), current: .disabled) == .policy(.recordOnly))

        #expect(refusal(try RecordedMeeting(), key: false) == .noKey(.xai))
        #expect(refusal(try RecordedMeeting(segments: nil)) == .noTranscript)
        #expect(refusal(try RecordedMeeting(segments: [])) == .noTranscript)
        #expect(refusal(try RecordedMeeting(segments: [.init(speaker: "me", start_ms: 0, end_ms: 1, text: "  ")])) == .noTranscript)

        let missing = try RecordedMeeting()
        try FileManager.default.removeItem(at: missing.dir.appendingPathComponent("meta.json"))
        #expect(refusal(missing) == .policy(.unreadable))

        let recording = try RecordedMeeting()
        try Data("{".utf8).write(to: recording.dir.appendingPathComponent("capture.json"))
        #expect(refusal(recording) == .policy(.interrupted))

        // The meeting being recorded right now is never a candidate.
        let live = try RecordedMeeting()
        let hold = ActiveCaptures.begin(live.dir)
        defer { hold.end() }
        #expect((try? live.plan()) == nil)
        do {
            _ = try live.plan()
        } catch {
            #expect(error == .policy(.recording))
        }
        live.remove()

        // A transcript from an earlier revision of the recording is not this meeting's transcript.
        let stale = try RecordedMeeting()
        var transcript = try Transcript.read(stale.dir)
        transcript.recordingRevision = UUID()
        try transcript.write(to: stale.dir)
        #expect(refusal(stale) == .noTranscript)

        for refusal in [SummaryRegeneration.Refusal.policy(.unreadable), .policy(.pinned(to: "anthropic")), .noTranscript,
                        .summariesOff, .noKey(.anthropic), .browseOnly] {
            #expect(refusal.errorDescription?.isEmpty == false)
        }
        #expect(SummaryRegeneration.Refusal.noKey(.anthropic).errorDescription == "No API key for Anthropic. Add one in Settings.")
    }

    @Test func thePlanSaysWhereTheTranscriptGoesBeforeAnythingIsSent() throws {
        let pinned = try RecordedMeeting(summary: "anthropic")
        defer { pinned.remove() }
        let plan = try pinned.plan(current: .anthropic)
        #expect(plan == .init(destination: .anthropic, model: "synthetic-model", pinned: true, consent: nil, replaces: false,
                              revision: pinned.revision, notes: false))
        #expect(plan.confirmation == "Sends this meeting’s transcript to Anthropic (synthetic-model).")
        var withCalendar = plan
        withCalendar.calendar = true
        #expect(withCalendar.confirmation.contains("event title and guest names"))
        #expect(!withCalendar.matches(plan))
        try pinned.write("## Summary\nOld.")
        #expect(try pinned.plan(current: .anthropic).confirmation
            == "Sends this meeting’s transcript to Anthropic (synthetic-model). The current summary is kept as summary.previous.md.")
        #expect(pinned.names == ["insights.json", "summary.json", "summary.md"])

        // Recorded before providers were pinned: the provider chosen now, and the plan says so.
        let legacy = try RecordedMeeting(policy: nil, summary: nil, revision: nil)
        defer { legacy.remove() }
        let old = try legacy.plan(current: .xai)
        #expect(old.destination == .xai && !old.pinned && old.revision == nil && old.consent != nil)
    }

    @Test func aMeetingWithNoRecordedProviderIsSentOnlyAfterThePersonConfirmedThisProvider() async throws {
        for policy in [nil, "xai", "parakeet"] as [String?] {
            let legacy = try RecordedMeeting(policy: policy, summary: nil, revision: policy == nil ? nil : UUID())
            defer { legacy.remove() }
            let called = Recorder<SummaryDestination>()
            let generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output = { request in
                called.add(request.destination)
                return .init(text: "## Summary\nFirst.", provider: "xai", model: "synthetic-model")
            }
            let plan = try legacy.plan()
            let ask = try #require(plan.consent)
            #expect(!plan.pinned && ask == MeetingPolicy.Ask(dir: legacy.dir, kind: .text, provider: "xai"))
            #expect(plan.confirmation == "Sends this meeting’s transcript to xAI (synthetic-model).")

            var result = await legacy.run(plan, generate: generate)
            #expect(!result.written && called.values.isEmpty && legacy.names.isEmpty)
            #expect(result.log == ["summary not regenerated: not confirmed. Sends this meeting’s transcript and notes to xAI."])

            // The person confirms xAI. That is recorded for xAI only.
            try MeetingPolicy.grant(ask)
            #expect(try legacy.plan().consent == nil)
            #expect(try legacy.plan(current: .anthropic).consent == MeetingPolicy.Ask(dir: legacy.dir, kind: .text, provider: "anthropic"))
            result = await legacy.run(plan, current: .anthropic, generate: generate)
            #expect(!result.written && called.values.isEmpty)
            #expect(result.log == ["summary not regenerated: the meeting or its settings changed"])
            result = await legacy.run(try legacy.plan(current: .anthropic), current: .anthropic, generate: generate)
            #expect(!result.written && called.values.isEmpty)

            // The plan shown before the confirmation is the one that runs after it.
            result = await legacy.run(plan, generate: generate)
            #expect(result.written && called.values == [.xai])
        }
    }

    @Test func aPlanIsCheckedAgainNotTrusted() async throws {
        let meeting = try RecordedMeeting(summary: "anthropic")
        defer { meeting.remove() }
        let called = Recorder<Bool>()
        let generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output = { _ in
            called.add(true)
            return .init(text: "## Summary\nSent.", provider: "xai", model: "synthetic-model")
        }
        // Plans built by hand: for another provider than the pin, claiming to be unpinned, or for another model.
        for forged in [
            SummaryRegeneration.Plan(destination: .xai, model: "synthetic-model", pinned: true, consent: nil, replaces: false, revision: meeting.revision),
            SummaryRegeneration.Plan(destination: .xai, model: "synthetic-model", pinned: false, consent: nil, replaces: false, revision: meeting.revision),
            SummaryRegeneration.Plan(destination: .anthropic, model: "another-model", pinned: true, consent: nil, replaces: false, revision: meeting.revision),
        ] {
            for current in [SummaryDestination.xai, .anthropic] {
                let result = await meeting.run(forged, current: current, generate: generate)
                #expect(!result.written && result.log == ["summary not regenerated: the meeting or its settings changed"])
            }
        }
        #expect(called.values.isEmpty && meeting.names.isEmpty)
        let honest = try meeting.plan(current: .anthropic)
        #expect(await meeting.run(honest, current: .anthropic, generate: generate).written)
    }

    @Test func aBrowseOnlyLaunchWritesNoSummary() async throws {
        let meeting = try RecordedMeeting()
        defer { meeting.remove() }
        let plan = try meeting.plan()
        let result = await EngineAccess.$scoped.withValue(true) {
            await meeting.run(plan, generate: { _ in .init(text: "## Summary\nSent.", provider: "xai", model: "synthetic-model") })
        }
        #expect(!result.written && meeting.names.isEmpty)
        #expect(result.log == ["summary not regenerated: Quilla is open for browsing only. Quit and open it normally to record or process meetings."])
    }

    @Test func aNewSummaryKeepsTheOneItReplacesAndEveryOneBeforeIt() async throws {
        let meeting = try RecordedMeeting()
        defer { meeting.remove() }
        try meeting.write("## Summary\nFirst.")
        let seen = Recorder<SummaryRequest>()
        let generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output = { request in
            seen.add(request)
            return try await Summarizer.summarize(request, using: ScriptedProvider(reply: SummaryFixtures.customerReply))
        }

        var result = await meeting.run(try meeting.plan(), template: .customerCall, generate: generate)
        #expect(result.written && result.failure == nil && result.replaced == "## Summary\nFirst.")
        #expect(result.log.first == "regenerating summary with xai/synthetic-model")
        #expect(result.log.last?.hasSuffix("(xai/synthetic-model, customer-call template)") == true)
        #expect(meeting.names == ["insights.json", "insights.previous.json", "summary.json", "summary.md", "summary.options.json",
                                  "summary.previous.json", "summary.previous.md"])
        #expect(meeting.text("summary.previous.md") == "## Summary\nFirst.")
        #expect(Transcript.currentSummary(in: meeting.dir, revision: meeting.revision)?.hasPrefix("## Summary\nThe Harbor Street pilot") == true)
        #expect(MeetingInsights.read(in: meeting.dir)?.title == "Harbor Street pilot and ledger sync")
        #expect(MeetingInsights.read(in: meeting.dir)?.template == "customer-call")
        let request = try #require(seen.values.first)
        #expect(request.template == .customerCall && request.destination == .xai && request.model == "synthetic-model")
        #expect(request.started == ISO8601DateFormatter().date(from: "2026-06-04T16:00:00Z"))
        #expect(SummaryTemplates.choice(in: meeting.dir) == "customer-call")

        // Again, without naming a template: the meeting's own choice is kept, and nothing is lost.
        let second = try #require(meeting.text("summary.md"))
        result = await meeting.run(try meeting.plan(), generate: { request in
            seen.add(request)
            return .init(text: "## Summary\nThird.", provider: "xai", model: "synthetic-model")
        })
        #expect(result.written && result.replaced == second)
        #expect(seen.values.last?.template == .customerCall)
        #expect(meeting.text("summary.md") == "## Summary\nThird." && meeting.text("summary.previous.md") == second)
        let older = meeting.names.filter { $0.hasPrefix("summary.previous-") && $0.hasSuffix(".md") }
        #expect(older.count == 1 && meeting.text(older[0]) == "## Summary\nFirst.")
        #expect(meeting.names.filter { $0.hasPrefix("insights.previous-") }.count == 1)
        #expect(meeting.names.filter { $0.hasPrefix("summary.previous-") && $0.hasSuffix(".json") }.count == 1)
        // The insights always describe the summary beside them, never an older one.
        let insights = try #require(MeetingInsights.read(in: meeting.dir))
        #expect(insights.gist == "Third." && insights.title == nil && insights.action_items.isEmpty)
    }

    @Test func yourNotesGoWithTheTranscriptAndThePlanSaysSo() async throws {
        let meeting = try RecordedMeeting()
        defer { meeting.remove() }
        let withoutNotes = try meeting.plan()
        #expect(!withoutNotes.notes)
        let file = "# Harbor St pilot <!-- 0:05 -->\n- export = 3 hrs every Friday!! <!-- 0:10 -->\n\nfollow up w/ hardware\n"
        try Data(file.utf8).write(to: meeting.dir.appendingPathComponent("notes.md"))
        let refused = await meeting.run(withoutNotes, generate: { _ in
            Issue.record("Sent notes that were not in the confirmation")
            throw CancellationError()
        })
        #expect(!refused.written)
        let plan = try meeting.plan()
        #expect(plan.notes && plan.confirmation == "Sends this meeting’s transcript and your notes to xAI (synthetic-model).")

        let provider = ScriptedProvider(reply: SummaryFixtures.customerReply)
        let result = await meeting.run(plan, generate: { request in
            try await Summarizer.summarize(request, using: provider)
        })
        #expect(result.written)
        let call = try #require(await provider.calls.first)
        #expect(call.system.contains(SummaryPrompt.notesRule))
        #expect(call.user.contains("<my_notes>\n[0:05] # Harbor St pilot\n[0:10] - export = 3 hrs every Friday!!\n\nfollow up w/ hardware\n</my_notes>"))
        #expect(!call.user.contains("<!--"))
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: meeting.dir.appendingPathComponent("summary.json"))) as? [String: Any]
        #expect(stored?["notes"] as? Bool == true)
        // The notes are read, never written.
        #expect(meeting.text("notes.md") == file)

        try Data(" \n\n".utf8).write(to: meeting.dir.appendingPathComponent("notes.md"))
        #expect(try !meeting.plan().notes)
    }

    @Test func aFailedAttemptLeavesTheCurrentSummaryExactlyAsItWas() async throws {
        let meeting = try RecordedMeeting()
        defer { meeting.remove() }
        try meeting.write("## Summary\nFirst.")
        let before = try Data(contentsOf: meeting.dir.appendingPathComponent("summary.json"))
        let result = await meeting.run(try meeting.plan(), generate: { _ in
            throw Summarizer.SummaryError.unreachable("offline")
        })
        #expect(!result.written && result.replaced == nil && result.failure?.kind == "offline" && result.failure?.retryable == true)
        #expect(meeting.names == ["insights.json", "summary.error.json", "summary.json", "summary.md"])
        #expect(try Data(contentsOf: meeting.dir.appendingPathComponent("summary.json")) == before)
        #expect(Transcript.currentSummary(in: meeting.dir, revision: meeting.revision) == "## Summary\nFirst.")

        // Trying again is the same call, and success clears the note.
        let retry = await meeting.run(try meeting.plan(), generate: { _ in
            .init(text: "## Summary\nSecond.", provider: "xai", model: "synthetic-model")
        })
        #expect(retry.written && !meeting.names.contains("summary.error.json"))
    }

    @Test func aMeetingWithoutASummaryGetsItsFirstOne() async throws {
        let meeting = try RecordedMeeting()
        defer { meeting.remove() }
        let result = await meeting.run(try meeting.plan(), generate: { _ in
            .init(text: "## Summary\nFirst.", provider: "xai", model: "synthetic-model")
        })
        #expect(result.written && result.replaced == nil && meeting.names == ["insights.json", "summary.json", "summary.md"])
    }

    @Test func aMeetingThatChangedSinceThePlanIsNotTouched() async throws {
        let meeting = try RecordedMeeting()
        defer { meeting.remove() }
        try meeting.write("## Summary\nFirst.")
        let plan = try meeting.plan()
        let called = Recorder<Bool>()
        let generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output = { _ in
            called.add(true)
            return .init(text: "## Summary\nLate.", provider: "xai", model: "synthetic-model")
        }

        // Resumed since the plan: a new revision.
        let resumed = SummaryRegeneration.Plan(destination: .xai, model: "synthetic-model", pinned: true, consent: nil, replaces: true, revision: UUID())
        var result = await meeting.run(resumed, generate: generate)
        #expect(result.log == ["summary not regenerated: the meeting or its settings changed"] && !result.written && called.values.isEmpty)

        // Recording again when the reply arrives: nothing is written or archived.
        let dir = meeting.dir
        result = await meeting.run(plan, generate: { request in
            try Data("{".utf8).write(to: dir.appendingPathComponent("capture.json"))
            return try await generate(request)
        })
        #expect(!result.written && result.replaced == nil && called.values.count == 1)
        #expect(meeting.names == ["insights.json", "summary.json", "summary.md"])
        #expect(meeting.text("summary.md") == "## Summary\nFirst.")
    }
}

struct SummaryTemplatesTests {
    private func folder(_ files: [String: String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
        return dir
    }

    @Test func aTemplateIsAPlainFile() throws {
        let template = try #require(SummaryTemplates.parse("""

        # Weekly staff
        > Wins, risks and asks for the Monday meeting

        ## Summary
        Two sentences.

        ## Wins
        One bullet each.
        """, file: "Weekly Staff"))
        #expect(template.id == "weekly-staff" && template.name == "Weekly staff")
        #expect(template.detail == "Wins, risks and asks for the Monday meeting")
        #expect(template.sections == "## Summary\nTwo sentences.\n\n## Wins\nOne bullet each.")

        let bare = try #require(SummaryTemplates.parse("Just three bullets on what matters.\r\n", file: "Short & sweet_v2"))
        #expect(bare.id == "short-sweet-v2" && bare.name == "Short & sweet_v2" && bare.detail == "Your template")
        #expect(bare.sections == "Just three bullets on what matters.")
        #expect(SummaryTemplates.parse("# Only a name\n", file: "x") == nil)
        #expect(SummaryTemplates.parse("  \n", file: "x") == nil)
        #expect(SummaryTemplates.parse("Body", file: "¡¡¡") == nil)
    }

    @Test func yourTemplatesJoinTheBuiltInOnesAndCanReplaceOne() throws {
        let dir = try folder([
            "weekly.md": "# Weekly staff\n## Summary\nTwo sentences.",
            "General.txt": "# My default\nThree bullets, then action items.",
            "weekly.txt": "# Duplicate id\nIgnored because weekly.md sorts first.",
            "empty.md": "",
            "notes.pdf": "# Not a template\nBody",
            ".hidden.md": "# Hidden\nBody",
            "huge.md": String(repeating: "x", count: 40_000),
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("folder.md"), withIntermediateDirectories: true)

        #expect(SummaryTemplates.custom(in: dir).map(\.id) == ["general", "weekly"])
        let all = SummaryTemplates.all(in: dir)
        #expect(all.map(\.id) == ["general", "one-on-one", "standup", "interview", "customer-call", "brainstorm", "weekly"])
        #expect(all[0].name == "My default" && all[0].sections == "Three bullets, then action items.")
        #expect(SummaryTemplates.template("weekly", in: dir)?.name == "Weekly staff")
        #expect(SummaryTemplates.template("gone", in: dir) == nil && SummaryTemplates.template(nil, in: dir) == nil)
        #expect(SummaryTemplates.all(in: dir.appendingPathComponent("missing")) == SummaryTemplate.builtIn)

        // A custom template still gets the rules the app relies on.
        var request = SummaryFixtures.request(SummaryFixtures.customer)
        request.template = try #require(SummaryTemplates.template("weekly", in: dir))
        let system = SummaryPrompt.system(request)
        #expect(system.contains("## Summary\nTwo sentences.") && system.contains(SummaryPrompt.grounding))
        #expect(system.contains(SummaryPrompt.titleLine) && system.contains(SummaryPrompt.actionItemFormat))
        #expect(system.hasSuffix(SummaryPrompt.safetyClause) && !system.contains("## Open questions"))
    }

    @Test func aStarterTemplateIsReadyToUseAndNeverOverwritesOne() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("templates")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let first = try SummaryTemplates.createStarter(in: dir)
        try Data("# Edited\nMine now.".utf8).write(to: first)
        let second = try SummaryTemplates.createStarter(in: dir)
        #expect(first.lastPathComponent == "my-template.md" && second.lastPathComponent == "my-template-2.md")
        #expect(try String(contentsOf: first, encoding: .utf8) == "# Edited\nMine now.")
        let templates = SummaryTemplates.custom(in: dir)
        #expect(templates.map(\.id) == ["my-template", "my-template-2"] && templates.map(\.name) == ["Edited", "My template"])
        #expect(templates[1].detail == "One line that describes it in menus" && templates[1].sections.hasPrefix("## Summary\n"))
        #expect(templates[1].sections.contains("## Action items"))
    }

    @Test func aMeetingUsesItsOwnChoiceThenTheDefaultThenGeneral() throws {
        let templates = try folder(["weekly.md": "# Weekly staff\nBody"])
        let meeting = try folder([:])
        defer {
            try? FileManager.default.removeItem(at: templates)
            try? FileManager.default.removeItem(at: meeting)
        }
        let suite = "quilla-summary-templates-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func resolved() -> String { SummaryTemplates.resolve(for: meeting, in: templates, defaults: defaults).id }

        #expect(resolved() == "general" && SummaryTemplates.choice(in: meeting) == nil)
        SummaryTemplates.setDefault("standup", defaults)
        #expect(resolved() == "standup" && SummaryTemplates.defaultID(defaults) == "standup")
        SummaryTemplates.remember("weekly", in: meeting)
        #expect(resolved() == "weekly" && SummaryTemplates.choice(in: meeting) == "weekly")
        #expect(try String(contentsOf: meeting.appendingPathComponent("summary.options.json"), encoding: .utf8) == #"{"template":"weekly"}"#)

        // A template file that was deleted since falls through instead of failing the summary.
        try FileManager.default.removeItem(at: templates.appendingPathComponent("weekly.md"))
        #expect(resolved() == "standup")
        SummaryTemplates.setDefault("also-gone", defaults)
        #expect(resolved() == "general")
        SummaryTemplates.remember(nil, in: meeting)
        #expect(SummaryTemplates.choice(in: meeting) == nil)
        #expect(!FileManager.default.fileExists(atPath: meeting.appendingPathComponent("summary.options.json").path))
        SummaryTemplates.setDefault("general", defaults)
        #expect(defaults.object(forKey: SummaryTemplates.defaultKey) == nil)

        try Data("not json".utf8).write(to: meeting.appendingPathComponent("summary.options.json"))
        #expect(SummaryTemplates.choice(in: meeting) == nil && resolved() == "general")
    }
}
