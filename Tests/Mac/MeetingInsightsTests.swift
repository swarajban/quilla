import Foundation
import Testing
@testable import quill

struct MeetingInsightsTests {
    @Test func readsTheStructureOfADefaultSummary() {
        let cleaned = SummaryMarkdown.clean(SummaryFixtures.customerReply, titled: true)
        let insights = MeetingInsights(title: cleaned.title, markdown: cleaned.body)
        #expect(insights.title == "Harbor Street pilot and ledger sync")
        #expect(insights.gist?.hasPrefix("The Harbor Street pilot is going well") == true)
        #expect(insights.gist?.hasSuffix("if a direct ledger sync existed.") == true)
        #expect(insights.decisions == ["The pilot continues at Harbor Street through the end of July."])
        #expect(insights.open_questions == ["Do the scanners work in the cold room?"])
        #expect(insights.topics == ["Weekly export", "Budget"])
        #expect(insights.action_items == [
            .init(text: "Send the draft ledger sync spec", owner: "You", mine: true, due: "Tuesday"),
            .init(text: "Ask the hardware team whether the scanners work in the cold room", owner: "You", mine: true, due: nil),
            .init(text: "Paste-free export for Mina", owner: nil, mine: false, due: nil),
        ])
    }

    @Test(arguments: [
        ("**Dana Whitfield**: Land the refund flow (due Thursday)", "Land the refund flow", "Dana Whitfield", "Thursday"),
        ("**Dana:** Land the refund flow (by end of Q3).", "Land the refund flow", "Dana", "end of Q3"),
        ("**Dana** — Land the refund flow (due: 12 June)", "Land the refund flow", "Dana", "12 June"),
        ("**Dana** - Land the refund flow", "Land the refund flow", "Dana", nil),
        ("[ ] **me**: Chase finance (due by noon)", "Chase finance", "You", "noon"),
        ("[x] **You**: Chase finance (two people asked)", "Chase finance (two people asked)", "You", nil),
        ("**Ari** will confirm projector availability on Thursday.", "will confirm projector availability on Thursday.", "Ari", nil),
        ("**Ship** the fix before the demo", "Ship the fix before the demo", nil, nil),
        ("**Follow up** to confirm the budget", "Follow up to confirm the budget", nil, nil),
        ("**Lee**: Confirm the venue (by phone)", "Confirm the venue (by phone)", "Lee", nil),
        ("**Lee**: Confirm the venue (by end of next week)", "Confirm the venue", "Lee", "end of next week"),
        ("**Lee**: Confirm the venue (by 5pm)", "Confirm the venue", "Lee", "5pm"),
        ("**Lee**: Confirm the venue (due whenever Dana is back)", "Confirm the venue", "Lee", "whenever Dana is back"),
        ("**Unassigned**: Book the room", "Book the room", nil, nil),
        ("Book the room (due Friday)", "Book the room", nil, "Friday"),
        ("Decide whether to buy (or rent) the projector", "Decide whether to buy (or rent) the projector", nil, nil),
        ("**Lee**: Compare (a) and (b) (due next Monday)", "Compare (a) and (b)", "Lee", "next Monday"),
        ("**Lee**: Bring the **two** poster directions", "Bring the two poster directions", "Lee", nil),
    ] as [(String, String, String?, String?)])
    func parsesActionItems(_ bullet: String, _ text: String, _ owner: String?, _ due: String?) {
        let item = MeetingInsights.action(bullet)
        #expect(item?.text == text)
        #expect(item?.owner == owner)
        #expect(item?.due == due)
        #expect(item?.mine == (owner == "You"))
    }

    @Test func emptyBulletsAreNotActionItems() {
        #expect(MeetingInsights.action("") == nil && MeetingInsights.action("**Dana**:") == nil)
    }

    @Test func toleratesTheWayProvidersActuallyWrite() {
        let insights = MeetingInsights(markdown: """
        ### **TL;DR:**
        - Short meeting.
        - Nothing blocked.

        ## Key Decisions
        * Start at dusk.
        Some stray prose that is not a decision.

        ## Next Steps:
        - **Ari** will confirm the projector.
          - a nested detail
        1. Check the rain plan

        ## Questions
        • Does it rain?

        ### A subtopic
        ## Poster design
        - Two directions.
        """)
        #expect(insights.gist == "Short meeting. Nothing blocked.")
        #expect(insights.decisions == ["Start at dusk."])
        #expect(insights.action_items == [.init(text: "will confirm the projector.", owner: "Ari", mine: false, due: nil),
                                          .init(text: "Check the rain plan", owner: nil, mine: false, due: nil)])
        #expect(insights.open_questions == ["Does it rain?"])
        #expect(insights.topics == ["Poster design"])
    }

    @Test func readsNumberedListsAndBoldLinesUsedAsHeadings() {
        let insights = MeetingInsights(markdown: """
        **Summary:**
        Short meeting.

        **Decisions**
        1. Start at dusk.
        2) Keep the screen low.

        **Action items:**
        1. **Ari**: Confirm the projector (due Thursday)
        2. Book the room

        **A bold remark that is not a section.**
        - Not an action item… but still under the last section, as written.
        """)
        #expect(insights.gist == "Short meeting.")
        #expect(insights.decisions == ["Start at dusk.", "Keep the screen low."])
        #expect(insights.action_items.prefix(2) == [
            .init(text: "Confirm the projector", owner: "Ari", mine: false, due: "Thursday"),
            .init(text: "Book the room", owner: nil, mine: false, due: nil),
        ])
    }

    @Test func aSummaryInAnotherShapeYieldsNothingRatherThanGuesses() {
        let insights = MeetingInsights(markdown: "We talked about the pilot.\n- Ari will check the projector.")
        #expect(insights.isEmpty)
        #expect(MeetingInsights(markdown: summary).action_items.map(\.owner) == ["Ari", "Lee", "Jo"])
    }

    @Test func readsBackWhatItWroteAndIgnoresWhatItCannotTrust() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(MeetingInsights.read(in: dir) == nil)

        var insights = MeetingInsights(title: "Courtyard pilot", markdown: summary)
        insights.recordingRevision = UUID()
        try insights.write(to: dir)
        #expect(MeetingInsights.read(in: dir) == insights)

        let url = dir.appendingPathComponent("insights.json")
        try Data(#"{"title":"Only a title","future_key":[1,2,3]}"#.utf8).write(to: url)
        let sparse = try #require(MeetingInsights.read(in: dir))
        #expect(sparse.title == "Only a title" && sparse.action_items.isEmpty && sparse.version == 1)
        try Data("not json".utf8).write(to: url)
        #expect(MeetingInsights.read(in: dir) == nil)
        try Data(count: 1_000_001).write(to: url)
        #expect(MeetingInsights.read(in: dir) == nil)
    }
}

struct SummaryMarkdownTests {
    @Test func tidiesAReplyWithoutChangingWhatItSays() {
        let cleaned = SummaryMarkdown.clean("""
        ```markdown
        Sure, here's the summary:
        # **"Courtyard pilot plan."**
        ## Summary   
        Three nights in June.



        * First
        • Second
          * nested
        ## Decisions
        + Start at dusk
        ```
        """, titled: true)
        #expect(cleaned.title == "Courtyard pilot plan")
        #expect(cleaned.body == """
        ## Summary
        Three nights in June.

        - First
        - Second
          - nested

        ## Decisions
        - Start at dusk
        """)
    }

    @Test func keepsCodeBlocksInsideAReply() {
        let reply = "## Summary\nRun this:\n\n```\n* not a list\n\n\n# not a heading\n```\nDone."
        let cleaned = SummaryMarkdown.clean(reply, titled: true)
        #expect(cleaned.body == reply)
        #expect(cleaned.body.hasSuffix("Done.") && cleaned.title == nil)
    }

    @Test func aReplyThatStartsWithProseKeepsIt() {
        let cleaned = SummaryMarkdown.clean("The plan is this:\nWe open in June.\n\n## Decisions\n- Dusk", titled: true)
        #expect(cleaned.body.hasPrefix("The plan is this:\nWe open in June.") && cleaned.title == nil)
    }

    @Test(arguments: [
        ("Courtyard pilot plan", "Courtyard pilot plan"), ("Title: Q3 budget review.", "Q3 budget review"),
        ("“Rain plan”", "Rain plan"), ("# Extra hashes", "Extra hashes"), ("`Refund` flow", "Refund flow"),
    ])
    func cleansTitles(_ raw: String, _ expected: String) {
        #expect(SummaryMarkdown.title(raw) == expected)
    }

    @Test func rejectsPlaceholderTitlesAndShortensEndlessOnes() {
        for raw in ["", "Meeting", "Meeting Summary", "**Summary**", "Untitled", "  "] {
            #expect(SummaryMarkdown.title(raw) == nil, "\(raw)")
        }
        let long = SummaryMarkdown.title(String(repeating: "courtyard ", count: 30))
        #expect(long?.count ?? 0 <= 91 && long?.hasSuffix("courtyard…") == true)
    }
}
