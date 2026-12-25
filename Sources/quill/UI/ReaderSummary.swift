import SwiftUI

/// Markdown laid out for reading: a summary today, and anything else the
/// reader shows that is written the same way.
struct MarkdownText: View {
    let markdown: String
    /// A leading heading with this title repeats what the surrounding view already says, so it is left out.
    var redundantTitle: String?
    /// Whether web and mail addresses can be clicked. Off for anything a model wrote, such as a
    /// summary: its addresses come from what was said in the meeting, so they are shown, not opened.
    var linking = false
    /// Words to highlight wherever they appear, such as the ones a search found.
    var marks: [String] = []

    var blocks: [Markdown.Block] {
        let blocks = Markdown.blocks(markdown)
        if case .heading(_, let title)? = blocks.first, let redundantTitle,
           title.caseInsensitiveCompare(redundantTitle) == .orderedSame { return Array(blocks.dropFirst()) }
        return blocks
    }

    var body: some View {
        let shown = blocks
        VStack(alignment: .leading, spacing: 12) {
            ForEach(shown.indices, id: \.self) { index in
                row(shown[index], first: index == 0).id(index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 16)).lineSpacing(6).textSelection(.enabled)
    }

    private static func heading(_ level: Int) -> Font {
        switch level {
        case ...2: .system(size: 24, weight: .semibold, design: .serif)
        case 3: .system(size: 19, weight: .semibold, design: .serif)
        default: .system(size: 16, weight: .semibold)
        }
    }

    @ViewBuilder private func row(_ block: Markdown.Block, first: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.styled(text, linking: linking, marks: marks))
                .font(Self.heading(level))
                .padding(.top, first ? 0 : level <= 2 ? 15 : 7)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            Text(Self.styled(text, linking: linking, marks: marks))
        case .item(let depth, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                switch marker {
                case .bullet:
                    Text("•").foregroundStyle(Color.rust).accessibilityHidden(true)
                case .number(let number):
                    Text("\(number).").monospacedDigit().foregroundStyle(Color.rust)
                case .task(let done):
                    Image(systemName: done ? "checkmark.square.fill" : "square")
                        .foregroundStyle(done ? Color.rust : Color.muted)
                        .accessibilityLabel(done ? "Done" : "To do")
                }
                Text(Self.styled(text, linking: linking, marks: marks))
            }
            .padding(.leading, CGFloat(depth) * 22)
        case .quote(let text):
            Text(Self.styled(text, linking: linking, marks: marks)).foregroundStyle(Color.muted)
                .padding(.leading, 15)
                .overlay(alignment: .leading) { Color.rust.opacity(0.45).frame(width: 3) }
        case .code(let text):
            ScrollView(.horizontal) {
                Text(text).font(.system(size: 13, design: .monospaced)).lineSpacing(3).padding(12)
            }
            .background(Color.muted.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        case .table(let rows):
            Grid(alignment: .topLeading, horizontalSpacing: 22, verticalSpacing: 9) {
                ForEach(rows.indices, id: \.self) { line in
                    GridRow {
                        ForEach(rows[line].indices, id: \.self) { cell in
                            Text(Self.styled(rows[line][cell], linking: linking, marks: marks)).fontWeight(line == 0 ? .semibold : nil)
                        }
                    }
                    if line == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                }
            }
            .font(.system(size: 15)).lineSpacing(4).padding(.vertical, 4)
        case .rule:
            Divider().padding(.vertical, 6)
        }
    }

    /// Inline Markdown as attributed text that takes its size from the surrounding font.
    static func styled(_ text: String, linking: Bool = false, marks: [String] = []) -> AttributedString {
        var result = AttributedString()
        for span in Markdown.inline(text) {
            var part = AttributedString(span.text)
            var intent = InlinePresentationIntent()
            if span.style.contains(.bold) { intent.insert(.stronglyEmphasized) }
            if span.style.contains(.italic) { intent.insert(.emphasized) }
            if span.style.contains(.strike) { intent.insert(.strikethrough) }
            if span.style.contains(.code) {
                intent.insert(.code)
                part.backgroundColor = Color.muted.opacity(0.13)
            }
            if !intent.isEmpty { part.inlinePresentationIntent = intent }
            if linking, let link = span.link { part.link = link }
            result += part
        }
        for mark in marks where !mark.isEmpty {
            var start = result.startIndex
            while let range = result[start...].range(of: mark, options: [.caseInsensitive, .diacriticInsensitive]),
                  range.upperBound > start {
                result[range].backgroundColor = Color.yellow.opacity(0.35)
                start = range.upperBound
            }
        }
        return result
    }
}
