import Foundation
import Testing
@testable import quill
#if canImport(AppKit)
import AppKit
import SwiftUI
#endif

private func styles(_ text: String) -> [String] {
    Markdown.inline(text).map { span in
        var marks = ""
        if span.style.contains(.bold) { marks += "b" }
        if span.style.contains(.italic) { marks += "i" }
        if span.style.contains(.code) { marks += "c" }
        if span.style.contains(.strike) { marks += "s" }
        if let link = span.link { marks += "@" + link.absoluteString }
        return marks.isEmpty ? span.text : "\(marks):\(span.text)"
    }
}

@Test func summaryBlocksCoverWhatSummariesAndNotesUse() {
    let blocks = Markdown.blocks("""
    ## Summary
    We’re opening the courtyard.
    Second line of the same paragraph.

    ### Decisions ###
    - **Keep** the screen low
      and off the lawn
    - Start at dusk
        - Doors 45 minutes before
        - [x] Captions booked
        - [ ] Rain plan
    * Other bullet
    1. First
    2) Second
    10. Tenth

    > Quoted
    > twice

    | Owner | Task |
    |:--|--:|
    | Ari | Sound check \\| Thursday |
    | Lee |
    Not | a table

    ```swift
    let seats = 80
      # not a heading
    ```
    ---
    #hashtag stays text
    - 
    """)
    #expect(blocks == [
        .heading(2, "Summary"),
        .paragraph("We’re opening the courtyard.\nSecond line of the same paragraph."),
        .heading(3, "Decisions"),
        .item(depth: 0, marker: .bullet, text: "**Keep** the screen low and off the lawn"),
        .item(depth: 0, marker: .bullet, text: "Start at dusk"),
        .item(depth: 1, marker: .bullet, text: "Doors 45 minutes before"),
        .item(depth: 1, marker: .task(done: true), text: "Captions booked"),
        .item(depth: 1, marker: .task(done: false), text: "Rain plan"),
        .item(depth: 0, marker: .bullet, text: "Other bullet"),
        .item(depth: 0, marker: .number("1"), text: "First"),
        .item(depth: 0, marker: .number("2"), text: "Second"),
        .item(depth: 0, marker: .number("10"), text: "Tenth"),
        .quote("Quoted\ntwice"),
        .table([["Owner", "Task"], ["Ari", "Sound check | Thursday"], ["Lee", ""], ["Not", "a table"]]),
        .code("let seats = 80\n  # not a heading"),
        .rule,
        .paragraph("#hashtag stays text\n-"),
    ])
    #expect(Markdown.blocks("").isEmpty && Markdown.blocks("\n\n  \n").isEmpty)
    #expect(Markdown.blocks("a\r\n\r\nb") == [.paragraph("a"), .paragraph("b")])
    #expect(Markdown.blocks("```\nunclosed") == [.code("unclosed")])
    #expect(Markdown.blocks("* * *\n**Bold** start\n2026. A year") == [.rule, .paragraph("**Bold** start"), .item(depth: 0, marker: .number("2026"), text: "A year")])
    #expect(Markdown.blocks("- one\n\n- two\n\ntext\n  - fresh") == [
        .item(depth: 0, marker: .bullet, text: "one"), .item(depth: 0, marker: .bullet, text: "two"),
        .paragraph("text"), .item(depth: 0, marker: .bullet, text: "fresh"),
    ])
}

@Test func inlineStylesLeaveOrdinaryPunctuationAlone() {
    #expect(styles("**Ari** will *confirm* `the_rig` ~~Friday~~ Thursday") ==
            ["b:Ari", " will ", "i:confirm", " ", "c:the_rig", " ", "s:Friday", " Thursday"])
    #expect(styles("***both*** and __bold__ and _soft_") == ["bi:both", " and ", "b:bold", " and ", "i:soft"])
    #expect(styles("**Keep the *screen* low.** Then") == ["b:Keep the ", "bi:screen", "b: low.", " Then"])
    for literal in ["Ship if p95<200ms and success>99%.", "Proceed if x<limit && y>floor.", "2 * 3 * 4 = 24",
                    "snake_case_name and file_name.txt", "unclosed **bold and *soft", "a ~ b ~~ c", "5 stars: *****",
                    "cost [approx] (USD)", "tick ` alone", "Stay <= 5 days; escalate >= 2 days."] {
        #expect(styles(literal) == [literal])
    }
    #expect(styles("escaped \\*stars\\* and \\_") == ["escaped *stars* and _"])
    #expect(styles("``a ` b`` and `**not bold**`") == ["c:a ` b", " and ", "c:**not bold**"])
    #expect(styles("note <!-- 12:34 --> kept<!-- open") == ["note  kept"])
    #expect(Markdown.plain("**Lee** brings [two posters](https://example.com/p) <!-- 0:05 -->") == "Lee brings two posters ")
}

@Test func linksOpenOnlyWebAndMail() {
    #expect(styles("See [the plan](https://example.com/plan \"Plan\") now") ==
            ["See ", "@https://example.com/plan:the plan", " now"])
    #expect(styles("[**bold** link](http://example.com)") == ["b@http://example.com:bold", "@http://example.com: link"])
    #expect(styles("Visit https://example.com/a_(b), then <https://example.org>.") ==
            ["Visit ", "@https://example.com/a_(b):https://example.com/a_(b)", ", then ", "@https://example.org:https://example.org", "."])
    #expect(styles("(https://example.com/x). Mail <mailto:lee@example.com>") ==
            ["(", "@https://example.com/x:https://example.com/x", "). Mail ", "@mailto:lee@example.com:mailto:lee@example.com"])
    for unsafe in ["[open](file:///etc/passwd)", "[open](javascript:alert(1))", "[open](x-quilla://do)", "[open](/relative)", "[open](https://)"] {
        #expect(Markdown.inline(unsafe).allSatisfy { $0.link == nil })
        #expect(Markdown.plain(unsafe).hasPrefix("open"))
    }
    #expect(Markdown.inline("<file:///etc/passwd> shttps://example.com").allSatisfy { $0.link == nil })
    #expect(Markdown.destination("https://example.com/a b") == nil && Markdown.destination(" mailto:a@example.com ") != nil)
}

@Test func markdownStaysQuickOnALongSummary() {
    let section = "## Topic\n- **Owner** will check the `rig` and https://example.com/a before *Thursday*\n\nPlain paragraph with x<limit && y>floor.\n"
    let long = String(repeating: section, count: 400)
    let clock = ContinuousClock()
    var spans = 0
    let elapsed = clock.measure {
        for block in Markdown.blocks(long) {
            if case .item(_, _, let text) = block { spans += Markdown.inline(text).count }
            if case .paragraph(let text) = block { spans += Markdown.inline(text).count }
        }
    }
    #expect(spans == 400 * 8)
    #expect(elapsed < .seconds(2))
}

#if canImport(AppKit)
private let richSummary = """
# Summary
We’re opening the east courtyard for a **three-night pilot** in June, *weather permitting*. Capacity stays under the `80`-seat limit if rows<9 && aisle>1.2 m.

## Decisions
1. **Keep the screen low.** Use a freestanding frame on the brick wall side.
2. Start at dusk rather than a fixed time.
   - Doors open 45 minutes before the screening.
   - Captions on all three nights.

## Action items
- [x] **Ari** confirmed projector availability
- [ ] **Lee** brings two poster directions to the next review
- [ ] **Jo** checks the rain plan, see https://example.com/rain-plan

### Budget
| Item | Owner | Cost |
|---|---|---|
| Screen frame | Ari | 420 |
| Chairs, 80 | Jo | 310 |

> “If it rains we move inside, no refunds needed.”

```
doors = dusk - 45 min
```

---
#### Open questions
Who signs off on the ~~Friday~~ Thursday sound check?
"""

@MainActor @Test func summaryMarkdownIsStyledAndRendered() async throws {
    #expect(MarkdownText(markdown: "# SUMMARY\nBody", redundantTitle: "Summary").blocks == [.paragraph("Body")])
    #expect(MarkdownText(markdown: "# Decisions\nBody", redundantTitle: "Summary").blocks.count == 2)
    #expect(MarkdownText(markdown: "# Summary\nBody").blocks.count == 2)
    let styled = MarkdownText.styled("**Ari** `rig` *soon* ~~no~~ [plan](https://example.com/p) x<limit")
    #expect(String(styled.characters) == "Ari rig soon no plan x<limit")
    let runs = styled.runs.map { (String(styled[$0.range].characters), $0.inlinePresentationIntent, $0.link) }
    #expect(runs.first { $0.0 == "Ari" }?.1 == .stronglyEmphasized)
    #expect(runs.first { $0.0 == "rig" }?.1 == .code)
    #expect(runs.first { $0.0 == "soon" }?.1 == .emphasized)
    #expect(runs.first { $0.0 == "no" }?.1 == .strikethrough)
    #expect(runs.first { $0.0 == "plan" }?.2 == URL(string: "https://example.com/p"))
    #expect(runs.filter { $0.2 != nil }.count == 1)

    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let page = ScrollView {
        MarkdownText(markdown: richSummary, redundantTitle: "Summary").padding(.horizontal, 48).padding(.vertical, 32)
    }
    .frame(width: 780, height: 1080).background(Color.paper).foregroundStyle(Color.type).tint(Color.rust)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 1080), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let view = NSHostingView(rootView: page)
    window.contentView = view
    window.orderFront(nil)
    defer { window.close() }
    for dark in [false, true] {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(450))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("summary-markdown-\(dark ? "dark" : "light").png"))
    }
}
#endif
