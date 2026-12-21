import Testing
@testable import quill

struct SummarizerTests {
    @Test func keepsNextStepsBetweenComparisons() {
        let summary = """
        Budget < 5 days.
        ## Next steps
        - Page if delay > 2 days.
        """
        #expect(Summarizer.sanitize(summary) == summary)
    }

    @Test(arguments: [
        "## Decisions\n- **Ship** if p95<200ms and success>99%.",
        "Budget<5 days.\n\n## Next steps\n- Page if delay>2 days.",
        "Stay <= 5 days; escalate >= 2 days.",
        "Proceed if x<limit && y>floor.",
        "Proceed if spend<budget and sales>target.",
        "Spend<budget\n## Decisions\n- cap=5, warn if cost>3.",
        "Spend<budget\n\n## Decisions\n- **Keep** the pilot.\n\n## Actions\n- Page if delay>2 days."
    ])
    func keepsComparisons(_ summary: String) {
        #expect(Summarizer.sanitize(summary) == summary)
    }

    @Test func removesMarkupWithoutSwallowingComparisons() {
        let summary = """
        Budget < 5 days. <strong>Ship</strong> now<i hidden>!</i><br/>
        - ![[chart]] ![graph](https://example.invalid/i) [plan](https://example.invalid/p)
        - <IMG
          alt="Q2 > Q1" src="https://example.invalid/pixel">Delay > 2 days.
        """
        #expect(Summarizer.sanitize(summary) == """
        Budget < 5 days. Ship now!
        - chart graph plan
        - Delay > 2 days.
        """)
    }

    @Test(arguments: [
        "<img src=https://example.invalid/pixel>",
        "<img hidden src='https://example.invalid/pixel' />",
        "<img src='https://example.invalid/pixel'width='1'>",
        "<img src=https://example.invalid/pixel alt=team's>",
        "<details open></details>",
        "<a href='https://example.invalid'></a>",
        "<https://example.invalid/path?q=1>",
        "<www.example.invalid>",
        "<mailto:test@example.invalid>",
        "<1team@example.invalid>",
        "<!-- hidden -->"
    ])
    func removesMarkupOnlyResponses(_ markup: String) {
        #expect(Summarizer.sanitize(markup).isEmpty)
    }
}
