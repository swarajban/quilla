import Foundation
import Testing
@testable import quill
#if canImport(AppKit)
import AppKit
import PDFKit
#endif

private let exportTurns: [Transcript.Segment] = [
    .init(speaker: "me", start_ms: 9000, end_ms: 16200, text: "Can we walk through the courtyard setup?"),
    .init(speaker: "Speaker 1", start_ms: 3_725_000, end_ms: 3_729_000, text: "We measured it yesterday."),
    .init(speaker: "them", start_ms: 3_731_000, end_ms: 3_738_000, text: "Keep the *projector* clear."),
]

@Test func exportWritesTheWholeMeetingAsMarkdown() {
    let started = Date(timeIntervalSince1970: 1_797_000_000)
    var export = MeetingExport(title: "Courtyard: cinema/planning\nnotes", started: started, length: "34 min",
                               summary: "## Summary\nThree-night pilot.\n\n## Decisions\n- Keep the screen low.", segments: exportTurns)
    let dateline = "\(started.formatted(date: .complete, time: .shortened)) · 34 min"
    #expect(export.dateline == dateline)
    #expect(export.markdown == """
    # Courtyard: cinema/planning
    notes

    \(dateline)

    ## Summary
    Three-night pilot.

    ## Decisions
    - Keep the screen low.

    ## Transcript

    **[0:09] You:** Can we walk through the courtyard setup?

    **[1:02:05] Speaker 1:** We measured it yesterday.

    **[1:02:11] Them:** Keep the *projector* clear.

    """)
    let day = started.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash))
    #expect(export.fileName == "\(day) Courtyard cinema planning notes")
    #expect(!export.fileName.contains("/") && !export.fileName.contains(":"))

    export.summary = "Plain opening line.\n- A point"
    export.length = nil
    export.segments = []
    #expect(export.markdown.hasPrefix("# Courtyard"))
    #expect(export.markdown.hasSuffix("## Summary\n\nPlain opening line.\n- A point\n"))
    #expect(!export.markdown.contains("## Transcript") && !export.dateline.contains("·") && !export.isEmpty)
    export.summary = ""
    #expect(export.isEmpty)
    export.title = String(repeating: "long ", count: 80)
    #expect(export.fileName.count <= 120 && !export.fileName.hasSuffix(" "))
}

#if canImport(AppKit)
@MainActor @Test func exportMakesRichTextAndAReadablePDF() throws {
    let rich = MeetingExport.rich(markdown: """
    ## Decisions
    1. **Keep** the `screen` *low*, see [the plan](https://example.com/plan) or [not this](file:///tmp/x)
    - [x] Captions ~~Friday~~ Thursday

    | Item | Cost |
    |---|---|
    | Frame | 420 |
    """)
    #expect(rich.string == "Decisions\n1.\tKeep the screen low, see the plan (https://example.com/plan) or not this (file:///tmp/x)\n☑\tCaptions Friday Thursday\nItem\tCost\nFrame\t420\n")
    func attributes(_ word: String) -> [NSAttributedString.Key: Any] {
        rich.attributes(at: (rich.string as NSString).range(of: word).location, effectiveRange: nil)
    }
    func traits(_ word: String) -> NSFontDescriptor.SymbolicTraits {
        (attributes(word)[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
    }
    #expect(traits("Keep").contains(.bold) && !traits("the screen").contains(.bold))
    #expect(traits("screen").contains(.monoSpace) && traits("low").contains(.italic) && traits("Decisions").contains(.bold))
    #expect(attributes("https://example.com/plan")[.link] == nil && attributes("the plan")[.link] == nil)
    #expect(attributes("Friday")[.strikethroughStyle] != nil)
    #expect(attributes("Keep")[.foregroundColor] == nil)

    let turns = MeetingExport.rich(turns: exportTurns)
    #expect(turns.string == "You  0:09\nCan we walk through the courtyard setup?\nSpeaker 1  1:02:05\nWe measured it yesterday.\nThem  1:02:11\nKeep the *projector* clear.\n")

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    #expect(MeetingExport.copy("## Decisions", rich: rich, to: board))
    #expect(board.string(forType: .string) == "## Decisions")
    let pasted = try #require(board.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) })
    #expect(pasted.string.trimmingCharacters(in: .newlines) == rich.string.trimmingCharacters(in: .newlines))

    let export = MeetingExport(title: "Courtyard cinema planning", started: Date(timeIntervalSince1970: 1_797_000_000),
                               length: "34 min", summary: "## Decisions\n- **Keep** the screen low.", segments: exportTurns)
    let short = try #require(PDFDocument(data: MeetingExport.pdf(export.rich, title: export.title)))
    #expect(short.pageCount == 1)
    let text = try #require(short.string)
    for words in ["Courtyard cinema planning", "34 min", "Keep the screen low.", "Transcript", "Speaker 1", "We measured it yesterday."] {
        #expect(text.contains(words))
    }
    #expect(short.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "Courtyard cinema planning")

    var long = export
    long.segments = (0..<3000).map { .init(speaker: $0.isMultiple(of: 2) ? "me" : "Speaker 1", start_ms: $0 * 4000, end_ms: $0 * 4000 + 3000,
                                           text: "Turn \($0): we measured it yesterday and the screen fits along the brick wall.") }
    let clock = ContinuousClock()
    var data = Data()
    let elapsed = clock.measure { data = MeetingExport.pdf(long.rich, title: long.title) }
    let pages = try #require(PDFDocument(data: data))
    print("export: 3000 turns, \(pages.pageCount) pages, \(data.count / 1024) KB in \(elapsed)")
    #expect(pages.pageCount > 50 && elapsed < .seconds(20))
    #expect(pages.page(at: pages.pageCount - 1)?.string?.contains("Turn 2999") == true)
    #expect(try #require(PDFDocument(data: MeetingExport.pdf(NSAttributedString(), title: "Empty"))).pageCount == 1)
}
#endif
