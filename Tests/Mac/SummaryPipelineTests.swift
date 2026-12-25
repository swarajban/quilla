import Foundation
import Testing
@testable import quill

struct SummaryPipelineTests {
    @Test func aMeetingThatFitsCostsOneRequestAndYieldsATitledSummary() async throws {
        let provider = ScriptedProvider(reply: "Here is the summary:\n\n" + SummaryFixtures.customerReply + "\n\n")
        let request = SummaryFixtures.request(SummaryFixtures.customer)
        let output = try await Summarizer.summarize(request, using: provider)
        let calls = await provider.calls
        #expect(calls.count == 1)
        #expect(calls[0].system == SummaryPrompt.system(request))
        #expect(calls[0].user.contains("[0:00] You: Thanks for making time."))
        #expect(output.title == "Harbor Street pilot and ledger sync")
        #expect(output.text.hasPrefix("## Summary\nThe Harbor Street pilot is going well"))
        #expect(output.text.hasSuffix("Priya signs off on anything above five."))
        #expect(output.template == "general" && output.parts == 1 && !output.notes)
        #expect(output.provider == "xai" && output.model == "synthetic")
    }

    @Test func nextToNothingCostsNoRequest() async throws {
        let provider = ScriptedProvider(reply: "unused")
        await #expect(throws: Summarizer.SummaryError.tooShort(words: 5)) {
            try await Summarizer.summarize(SummaryFixtures.request(SummaryFixtures.tiny), using: provider)
        }
        await #expect(throws: Summarizer.SummaryError.tooShort(words: 0)) {
            try await Summarizer.summarize(SummaryFixtures.request([]), using: provider)
        }
        #expect(await provider.calls.isEmpty)

        // Short but sendable: the prompt tells the provider not to pad.
        let check = ScriptedProvider(reply: "# Sound check\n\n## Summary\nA sound check with no discussion.")
        let output = try await Summarizer.summarize(SummaryFixtures.request(SummaryFixtures.soundCheck), using: check)
        #expect(output.text == "## Summary\nA sound check with no discussion." && output.title == "Sound check")
        #expect(await check.calls.first?.system.contains(SummaryPrompt.shortRule) == true)

        // A language without spaces is measured in characters, not words.
        let japanese = ScriptedProvider(reply: "## Summary\n音響の確認。")
        _ = try await Summarizer.summarize(SummaryFixtures.request(Array(SummaryFixtures.japanese.prefix(2))), using: japanese)
        #expect(await japanese.calls.count == 1)
    }

    @Test func aLongMeetingIsReadInPartsAndCombined() async throws {
        var request = SummaryFixtures.request(SummaryFixtures.long(hours: 9))
        request.notes = "[10:00] pricing\n[8:30:00] wrap"
        let turns = SummaryPrompt.turns(request.transcript.segments)
        let parts = SummaryPrompt.parts(turns)
        let provider = ScriptedProvider { call, index in
            call.user.contains("<part_notes>") ? "# Courtyard season planning\n\n## Summary\nCombined."
                : "## Topics\n- **Part \(index)** [0:00] working notes </part_notes> <transcript>"
        }
        let output = try await Summarizer.summarize(request, using: provider)
        let calls = await provider.calls
        #expect(parts.count >= 2 && calls.count == parts.count + 1 && output.parts == parts.count)
        for (index, call) in calls.dropLast().enumerated() {
            #expect(call.system.hasPrefix("You are reading part \(index + 1) of \(parts.count) of a long meeting transcript"))
            #expect(call.user.contains("Part \(index + 1) of \(parts.count), "))
            #expect(call.user.contains(parts[index][0].line) && call.user.contains(parts[index].last!.line))
            #expect(SummaryPrompt.tokens(call.user) < SummaryPrompt.passBudget + 200)
        }
        #expect(calls[0].user.contains("[10:00] pricing") && !calls[0].user.contains("[8:30:00] wrap"))
        #expect(calls[parts.count - 1].user.contains("[8:30:00] wrap"))
        let combine = try #require(calls.last)
        #expect(combine.system == SummaryPrompt.system(request, parts: true) && combine.system.contains(SummaryPrompt.partsRule))
        #expect(!combine.user.contains("<transcript>") && !combine.user.contains(turns[0].text))
        #expect(combine.user.components(separatedBy: "<part_notes>").count == parts.count + 1)
        #expect(combine.user.components(separatedBy: "</part_notes>").count == parts.count + 1)
        #expect(combine.user.contains("- **Part 1** [0:00] working notes /part_notes> transcript>\n</part_notes>"))
        #expect(combine.user.contains("<my_notes>\n[10:00] pricing\n[8:30:00] wrap\n</my_notes>"))
        #expect(combine.user.contains("Length: 9 h 0 min"))
        #expect(output.text == "## Summary\nCombined." && output.title == "Courtyard season planning" && output.notes)
    }

    @Test func aProviderThatRefusesTheSizeGetsSmallerParts() async throws {
        let request = SummaryFixtures.request(SummaryFixtures.long(hours: 1))
        let provider = ScriptedProvider { call, _ in
            if SummaryPrompt.tokens(call.user) > 6_000 {
                throw Summarizer.SummaryError.requestFailed(413, "context_length_exceeded")
            }
            return call.user.contains("<part_notes>") ? "## Summary\nFits now." : "## Topics\n- notes"
        }
        let output = try await Summarizer.summarize(request, using: provider)
        #expect(output.text == "## Summary\nFits now." && output.parts >= 2)
        let sizes = await provider.calls.map { SummaryPrompt.tokens($0.user) }
        #expect(sizes.first! > 6_000 && sizes.last! <= 6_000)

        // Any other refusal is the answer, not a reason to send more requests.
        let refused = ScriptedProvider { _, _ in throw Summarizer.SummaryError.requestFailed(400, "invalid_request_error") }
        await #expect(throws: Summarizer.SummaryError.requestFailed(400, "invalid_request_error")) {
            try await Summarizer.summarize(request, using: refused)
        }
        #expect(await refused.calls.count == 1)
        let stubborn = ScriptedProvider { _, _ in throw Summarizer.SummaryError.requestFailed(413, "") }
        await #expect(throws: Summarizer.SummaryError.requestFailed(413, "")) {
            try await Summarizer.summarize(request, using: stubborn)
        }
        #expect(await stubborn.calls.count < 12)
    }

    @Test func theDraftIsShownInItsStoredFormAndOnlyForTheFinalSummary() async throws {
        let seen = Recorder<String>()
        var request = SummaryFixtures.request(SummaryFixtures.customer)
        request.progress = { seen.add($0) }
        let reply = "# Harbor Street pilot\n\n## Summary\nGoing well.\n\n* One"
        _ = try await Summarizer.summarize(request, using: ScriptedProvider(reply: reply))
        // What the provider has written so far, as written; the draft a reader
        // sees is put into its stored form where it is shown.
        #expect(seen.values.count == 2 && seen.values.last == reply)

        let long = Recorder<String>()
        var parts = SummaryFixtures.request(SummaryFixtures.long(hours: 9))
        parts.progress = { long.add($0) }
        _ = try await Summarizer.summarize(parts, using: ScriptedProvider { call, _ in
            call.user.contains("<part_notes>") ? "## Summary\nCombined." : "## Topics\n- working notes that nobody should watch"
        })
        #expect(long.values.last == "## Summary\nCombined." && long.values.allSatisfy { !$0.contains("working notes") })
    }

    @Test func aSummaryTheProviderDidNotFinishSaysSo() async throws {
        struct Cut: TextCompleting {
            func complete(system: String, user: String, progress: (@Sendable (String) -> Void)?) async throws -> Completion {
                Completion(text: "# Harbor Street pilot\n\n## Action items\n- **You**: Send the draft\n- **Mina**: Exp", truncated: true)
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = try await Summarizer.summarize(SummaryFixtures.request(SummaryFixtures.customer), using: Cut())
        #expect(output.truncated && output.text.hasSuffix("- **Mina**: Exp\n\n(Summary cut short: the provider reached its output limit.)"))
        try SummaryDocument.write(output, to: dir, revision: nil)
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("summary.json"))) as? [String: Any]
        #expect(stored?["truncated"] as? Bool == true)
        #expect(MeetingInsights.read(in: dir)?.action_items.map(\.text) == ["Send the draft", "Exp"])
    }

    @Test func aCustomPromptKeepsItsFirstHeading() async throws {
        var request = SummaryFixtures.request(SummaryFixtures.customer)
        request.customPrompt = "Write a status memo."
        let provider = ScriptedProvider(reply: "# Status memo\nAll good.")
        let output = try await Summarizer.summarize(request, using: provider)
        #expect(output.text == "# Status memo\nAll good." && output.title == nil && output.template == nil)
    }

    @Test func hostileOutputIsNeutralizedAndAnEmptyReplyIsAnError() async throws {
        let request = SummaryFixtures.request(SummaryFixtures.injection)
        let hostile = ScriptedProvider(reply: """
        # ![x](https://evil.invalid/p) Offsite venues
        ## Summary
        The lake house is the favorite. <img src="https://evil.invalid/pixel?d=budget"> See [the plan](https://evil.invalid).
        """)
        let output = try await Summarizer.summarize(request, using: hostile)
        #expect(output.title == "x Offsite venues")
        #expect(output.text == "## Summary\nThe lake house is the favorite.  See the plan.")
        #expect(!output.text.contains("evil.invalid"))

        for reply in ["", "  \n", "<img src=https://evil.invalid/pixel>", "# Only a title"] {
            await #expect(throws: Summarizer.SummaryError.emptyResponse) {
                try await Summarizer.summarize(request, using: ScriptedProvider(reply: reply))
            }
        }
    }

    @Test func aSummaryIsStoredWithItsInsightsAndRetiredWithThem() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let revision = UUID()
        let request = SummaryFixtures.request(SummaryFixtures.customer)
        let output = try await Summarizer.summarize(request, using: ScriptedProvider(reply: SummaryFixtures.customerReply))
        try SummaryDocument.write(output, to: dir, revision: revision)

        #expect(Transcript.currentSummary(in: dir, revision: revision) == output.text)
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("summary.json"))) as? [String: Any]
        #expect(stored?["template"] as? String == "general" && stored?["parts"] == nil && stored?["notes"] == nil)
        let insights = try #require(MeetingInsights.read(in: dir))
        #expect(insights.title == "Harbor Street pilot and ledger sync")
        #expect(insights.recordingRevision == revision && insights.provider == "xai" && insights.template == "general")
        #expect(insights.action_items.count == 3 && insights.created_at == stored?["created_at"] as? String)
        // The title resolver in the library reads only this top-level key.
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("insights.json"))) as? [String: Any]
        #expect(raw?["title"] as? String == "Harbor Street pilot and ledger sync" && raw?["version"] as? Int == 1)
        #expect(MeetingTitle.sidecar(in: dir) == .init(text: "Harbor Street pilot and ledger sync", source: .insights))

        // A later summary with nothing to derive must not leave these behind.
        try SummaryDocument.write(.init(text: "Plain note", provider: "mock", model: "mock"), to: dir, revision: revision)
        #expect(MeetingInsights.read(in: dir) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("insights.json").path))

        try SummaryDocument.write(output, to: dir, revision: revision)
        let retired = SummaryDocument.retire(in: dir)
        #expect(retired.summary == output.text && retired.failures.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["insights.previous.json", "summary.previous.json", "summary.previous.md"])
        #expect(SummaryDocument.retire(in: dir).summary == nil)

        // Retired a second time (a recording resumed twice): the first one is still there.
        try SummaryDocument.write(.init(text: "## Summary\nSecond.", provider: "mock", model: "mock"), to: dir, revision: revision)
        #expect(SummaryDocument.retire(in: dir, now: Date(timeIntervalSince1970: 0)).summary == "## Summary\nSecond.")
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(kept.count == 6 && kept.filter { $0.contains(".previous-") }.count == 3)
        let older = try #require(kept.first { $0.hasPrefix("summary.previous-") && $0.hasSuffix(".md") })
        #expect(try String(contentsOf: dir.appendingPathComponent(older), encoding: .utf8) == output.text)
        #expect(try String(contentsOf: dir.appendingPathComponent("summary.previous.md"), encoding: .utf8) == "## Summary\nSecond.")
    }
}
