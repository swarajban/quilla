import Foundation
import Testing
@testable import quill

/// A summary can be up to about 32 KB of whatever a prompt-injected model
/// was talked into writing. Cleaning it must stay quick whatever it is, or
/// one hostile meeting stalls every meeting queued behind it.
struct SummarySanitizerTimingTests {
    static let hostile: [(String, String)] = [
        ("open brackets", "["), ("close brackets", "]"), ("image openers", "!["), ("embed openers", "![["),
        ("link openers", "[a]("), ("bare link joints", "]("), ("nested parens", "](("), ("web link openers", "](https://x "),
        ("web links", "[a](https://example.invalid/p) "), ("open parens", "("), ("angle brackets", "<"),
        ("comment openers", "<!"), ("comment starts", "<!-- "), ("tag openers", "<a "), ("image tags", "<img "),
        ("quoted attributes", "<a b=\""), ("single-quoted attributes", "<img src='"), ("addresses", "<a@"),
        ("autolinks", "<https://"), ("reference labels", "[r]: "), ("reference lines", "[r]:\n"), ("bangs", "!"),
        ("backslashes", "\\"), ("escaped brackets", "\\]("), ("fences", "```\n"), ("headings", "# \n"), ("bullets", "* \n"),
    ]

    @Test(arguments: hostile)
    func cleaningStaysLinearOnHostileInput(_ name: String, _ unit: String) {
        measure(name, unit)
    }

    @Test(arguments: ["b=:::", "b=: "])
    func partialTagWhileStreaming(_ unit: String) {
        measure("unclosed tag \(unit)", unit, prefix: "<a ")
    }

    private func measure(_ name: String, _ unit: String, prefix: String = "") {
        var worst = 0.0
        for size in [32_000, 128_000] {
            let text = prefix + String(repeating: unit, count: size / unit.utf8.count)
            let start = Date()
            let cleaned = SummaryMarkdown.clean(text, titled: true)
            _ = MeetingInsights(title: cleaned.title, markdown: cleaned.body)
            let seconds = Date().timeIntervalSince(start)
            worst = max(worst, seconds)
            // Generous enough for a debug build on a busy runner; the quadratic
            // cases this guards against took 9 s at 32 KB.
            #expect(seconds < (size == 32_000 ? 1.0 : 4.0), "\(name) × \(size / 1000) KB took \(seconds) s")
        }
        if ProcessInfo.processInfo.environment["QUILL_PRINT_TIMINGS"] == "1" { print("TIMING \(name): \(worst)") }
    }

    @Test func aRealisticSummaryIsCleanedInAFewMilliseconds() {
        let text = String(repeating: SummaryFixtures.customerReply + "\n\n", count: 8)
        let start = Date()
        for _ in 0..<20 { _ = SummaryMarkdown.clean(text, titled: true) }
        #expect(Date().timeIntervalSince(start) / 20 < 0.25)
    }
}
