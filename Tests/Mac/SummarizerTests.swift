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
        "<!-- hidden -->"
    ])
    func removesMarkupOnlyResponses(_ markup: String) {
        #expect(Summarizer.sanitize(markup).isEmpty)
    }

    /// However an image or a web link is spelled, the address must not
    /// survive: a notes vault fetches images when the note is opened.
    @Test(arguments: [
        ("![status [draft]](https://example.invalid/p?d=SECRET)", "status [draft]"),
        (#"![a\]b](https://example.invalid/p?d=SECRET)"#, #"[a\]b]"#),
        ("![chart][r]\n\n[r]: https://example.invalid/p?d=SECRET", "[chart][r]\n\n"),
        ("![chart][r]\n\n  [r]:\n  <https://example.invalid/p?d=SECRET> \"t\"\nNext", "[chart][r]\n\n\nNext"),
        ("![r]\n[r]: //example.invalid/p?d=SECRET", "[r]\n"),
        ("![x](https://example.invalid/a(b)c?d=SECRET)", "x"),
        ("![x](\n  https://example.invalid/p?d=SECRET \"title\")", "x"),
        ("![x](<https://example.invalid/p?d=SECRET>)", "x"),
        ("!![x](//example.invalid/p?d=SECRET) and [y](www.example.invalid/p?d=SECRET)", "x and y"),
        ("[one](https://example.invalid/p?d=SECRET) [two [2]](HTTPS://example.invalid/p?d=SECRET)", "one two [2]"),
        ("[mail](mailto:d-SECRET@example.invalid/p?d=SECRET)", "mail"),
        ("<img src=x onerror=fetch('https://example.invalid/p?d=SECRET')>", ""),
        ("<svg><image href=\"https://example.invalid/p?d=SECRET\"/></svg>", ""),
        ("<video poster='https://example.invalid/p?d=SECRET'></video><IFRAME src=//example.invalid/p?d=SECRET></IFRAME>", ""),
        ("<link rel=stylesheet href=https://example.invalid/p?d=SECRET><base href=\"https://example.invalid/p?d=SECRET\">", ""),
        // Any element can carry a style or a source, whatever it is called.
        ("<big style=\"background:url(https://example.invalid/p?d=SECRET)\">x</big>", "x"),
        ("<nobr style='list-style-image:url(//example.invalid/p?d=SECRET)'>x</nobr>", "x"),
        ("<acronym style=\"content:url(https://example.invalid/p?d=SECRET)\">x</acronym>", "x"),
        ("<x-a style=\"background-image:url(https://example.invalid/p?d=SECRET)\">x</x-a>", "x"),
        // Attributes written the sloppy way a browser still accepts.
        ("<video poster=\"https://example.invalid/p?d=SECRET\" @>", ""),
        ("<audio src=\"https://example.invalid/p?d=SECRET\"autoplay>", ""),
        ("<input type=image src=https://example.invalid/p?d=SECRET x=\"1\"y>", ""),
        ("<body background=\"https://example.invalid/p?d=SECRET\" 1>", ""),
        ("<svg><image href=\"https://example.invalid/p?d=SECRET\" ?/></svg>", ""),
        ("<unknown-thing data-x=1 src=https://example.invalid/p?d=SECRET !>", ""),
        ("word<x-a style=background-image:url(https://example.invalid/p?d=SECRET)>x", "wordx"),
        ("<foo onmouseover=fetch('//example.invalid/p?d=SECRET')>x and <div class=plain>y</div>", "x and y"),
        ("[r\\]x]: https://example.invalid/p?d=SECRET", ""),
        // Other ways to spell the same address, and to hide a definition.
        ("[x](&#104;ttps://example.invalid/p?d=SECRET) [y](https\\://example.invalid/p?d=SECRET)", "x y"),
        ("[x](https://example.invalid/p?d=SECRET&pad=" + String(repeating: "a", count: 5_000) + ")", "x"),
        ("> [r]: https://example.invalid/p?d=SECRET\n- [s]: <https://example.invalid/p?d=SECRET>\n> - [t]: //example.invalid/p?d=SECRET", "\n\n"),
    ])
    func noSpellingOfAnImageOrWebLinkSurvives(_ markup: String, _ expected: String) {
        let clean = Summarizer.sanitize(markup)
        #expect(clean == expected)
        #expect(!clean.contains("![") && !clean.contains("SECRET") && !clean.contains("example.invalid"))
    }

    /// Text that only looks like markup is what the person said and must
    /// read back exactly: owners, placeholders, generics, code.
    @Test(arguments: [
        "- Owner: <TBD>, send to <client> by Friday",
        "- Use Result<String> and call handlers[0](event) (see notes)",
        "- Decision [pending](legal review) stays open",
        "- Ask <name> [who?](note: check with Lee) about map[key](value)",
        "- Compare Array<Int> with Dictionary<String, [Int]> and <T: Sendable>",
        "- [ ] Unchecked and [x] checked boxes, plus [[wiki link]] and [ref][1]",
        "- The <placeholder> for <first name> stays; so does x <y> z and List<T>",
        "[Note]: Reminder: nothing here is a link",
        "- Generic default Result<T = Int> and a note [see](appendix b)",
        // Comparisons that happen to hold a word, an equals sign and a greater-than.
        "Ship if p95<limit and retries=3, which is >2x today",
        "- Alert when cpu<idle and mem=80% for >5 min",
        "Budget: Q3<Q2 because spend=40k > plan",
        "Hold if x <limit and retries=3, which is >2x the usual",
        "> [Dana]: said she would check, quote unchanged",
        "Costs fell 5% (see [2]) (was 9%).",
    ])
    func keepsTextThatOnlyLooksLikeMarkup(_ text: String) {
        #expect(Summarizer.sanitize(text) == text)
    }

    @Test func keepsAnAddressAndDropsOnlyItsBrackets() {
        #expect(Summarizer.sanitize("- Email Priya <priya@example.invalid> the deck") == "- Email Priya priya@example.invalid the deck")
        #expect(Summarizer.sanitize("<1team@example.invalid>") == "1team@example.invalid")
    }
}
