import Foundation
import Testing
@testable import quill

@MainActor @Test func summaryConfirmationIsOnlyForTheMeetingAndPlanShown() async throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Bridge design")
    let library = MeetingLibrary(root: fixture.root, index: nil)
    library.select(dir)
    let ask = MeetingPolicy.Ask(dir: dir, kind: .text, provider: "xai")
    let plan = SummaryRegeneration.Plan(destination: .xai, model: "fixture", pinned: false,
                                        consent: ask, replaces: false, revision: nil)
    let changed = SummaryRegeneration.Plan(destination: .xai, model: "updated", pinned: false,
                                           consent: ask, replaces: false, revision: nil)
    var calls = 0
    library.generateSummary = { folder, template, confirmed in
        #expect(folder == dir && template == "general" && confirmed == plan)
        #expect(library.generatingSummaries.contains(dir))
        calls += 1
    }
    defer { library.generateSummary = nil }
    let consent = dir.appendingPathComponent("consent.json")
    for index in 0..<4 {
        library.readOnly = index == 1
        library.startingDir = index == 2 ? dir : nil
        library.select(index == 3 ? nil : dir)
        do {
            try await ReaderGenerate.submit(plan, for: dir, template: nil, library: library) { _ in
                index == 0 ? changed : plan
            }
            Issue.record("Stale or unavailable meeting accepted a request")
        } catch is MeetingWork.SummaryRefused {}
        #expect(!FileManager.default.fileExists(atPath: consent.path))
        #expect(calls == 0 && library.generatingSummaries.isEmpty)
    }
    library.select(dir)
    try await ReaderGenerate.submit(plan, for: dir, template: "general", library: library) { _ in plan }
    #expect(FileManager.default.fileExists(atPath: consent.path))
    #expect(calls == 1 && library.generatingSummaries.isEmpty)
}
