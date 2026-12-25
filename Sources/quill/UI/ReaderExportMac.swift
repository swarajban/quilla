import SwiftUI
import UniformTypeIdentifiers

extension MeetingExport {
    init(meeting: LocalMeeting, document: LocalMeeting.Document) {
        let title = meeting.named?.source == .calendar ? "Meeting" : meeting.title
        self.init(title: title, started: meeting.started, length: meeting.interrupted ? nil : meeting.length,
                  summary: document.summary, segments: document.transcript?.segments ?? [])
    }

    // MARK: - Rich text

    /// No colour is set on body text, so pasted text takes the destination's own colour in light or dark.
    @MainActor private static func font(_ size: CGFloat, bold: Bool = false, italic: Bool = false, code: Bool = false) -> NSFont {
        let font = code ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: bold ? .bold : .regular)
            : NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        return italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
    }

    private static func paragraph(indent: CGFloat = 0, hanging: CGFloat = 0, before: CGFloat = 0, after: CGFloat = 7,
                                  tabs: [CGFloat] = []) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = indent
        style.headIndent = indent + hanging
        style.tabStops = (tabs.isEmpty ? [indent + hanging] : tabs).map { NSTextTab(textAlignment: .left, location: $0) }
        style.paragraphSpacingBefore = before
        style.paragraphSpacing = after
        style.lineSpacing = 2
        return style
    }

    @MainActor private static func line(_ text: String, size: CGFloat = 13, bold: Bool = false, lead: String = "",
                                        style: NSParagraphStyle, gray: Bool = false) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var base: [NSAttributedString.Key: Any] = [.paragraphStyle: style, .font: font(size, bold: bold)]
        if gray { base[.foregroundColor] = NSColor.gray }
        result.append(NSAttributedString(string: lead, attributes: base))
        for span in Markdown.inline(text) {
            var attributes = base
            attributes[.font] = font(size, bold: bold || span.style.contains(.bold), italic: span.style.contains(.italic),
                                     code: span.style.contains(.code))
            if span.style.contains(.strike) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            result.append(NSAttributedString(string: span.text, attributes: attributes))
        }
        result.append(NSAttributedString(string: "\n", attributes: base))
        return result
    }

    /// Markdown as rich text for the pasteboard, sharing and PDF. Addresses stay visible text and are never made into links.
    @MainActor static func rich(markdown: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for block in Markdown.blocks(markdown) {
            switch block {
            case .heading(let level, let text):
                result.append(line(text, size: level <= 1 ? 22 : level == 2 ? 17 : 14, bold: true,
                                   style: paragraph(before: result.length == 0 ? 0 : 10, after: 6)))
            case .paragraph(let text):
                result.append(line(text, style: paragraph()))
            case .item(let depth, let marker, let text):
                let lead: String = switch marker {
                case .bullet: "•\t"
                case .number(let number): "\(number).\t"
                case .task(let done): done ? "☑\t" : "☐\t"
                }
                result.append(line(text, lead: lead, style: paragraph(indent: CGFloat(depth) * 18, hanging: 20, after: 4)))
            case .quote(let text):
                result.append(line(text, style: paragraph(indent: 16), gray: true))
            case .code(let text):
                result.append(NSAttributedString(string: text + "\n", attributes: [
                    .font: font(13, code: true), .paragraphStyle: paragraph(indent: 12)]))
            case .table(let rows):
                let width = CGFloat(max(1, rows.first?.count ?? 1))
                let stops = (1..<8).map { CGFloat($0) * (440 / width) }
                for (index, row) in rows.enumerated() {
                    result.append(line(row.joined(separator: "\t"), bold: index == 0, style: paragraph(after: 3, tabs: stops)))
                }
            case .rule:
                result.append(NSAttributedString(string: "\n", attributes: [.font: font(6), .paragraphStyle: paragraph(after: 0)]))
            }
        }
        return result
    }

    /// Turns as rich text: who and when on one line, what they said beneath.
    @MainActor static func rich(turns: [Transcript.Segment]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let heading = paragraph(before: 5, after: 1), body = paragraph(after: 6)
        for turn in turns {
            result.append(NSAttributedString(string: turn.displayName, attributes: [.font: font(13, bold: true), .paragraphStyle: heading]))
            result.append(NSAttributedString(string: "  \(Transcript.clock(turn.start_ms))\n", attributes: [
                .font: font(11), .foregroundColor: NSColor.gray, .paragraphStyle: heading]))
            result.append(NSAttributedString(string: turn.text + "\n", attributes: [.font: font(13), .paragraphStyle: body]))
        }
        return result
    }

    /// The whole meeting as rich text.
    @MainActor var rich: NSAttributedString {
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: title + "\n", attributes: [
            .font: Self.font(24, bold: true), .paragraphStyle: Self.paragraph(after: 3)]))
        result.append(NSAttributedString(string: dateline + "\n", attributes: [
            .font: Self.font(12), .foregroundColor: NSColor.gray, .paragraphStyle: Self.paragraph(after: 14)]))
        if !summary.isEmpty { result.append(Self.rich(markdown: summary)) }
        if !segments.isEmpty {
            result.append(NSAttributedString(string: "Transcript\n", attributes: [
                .font: Self.font(17, bold: true), .paragraphStyle: Self.paragraph(before: 14, after: 6)]))
            result.append(Self.rich(turns: segments))
        }
        return result
    }

    // MARK: - PDF

    /// Rich text laid out on pages (Letter where that is the custom, A4 elsewhere), black on white.
    @MainActor static func pdf(_ text: NSAttributedString, title: String) -> Data {
        let page = Locale.current.measurementSystem == .us ? CGSize(width: 612, height: 792) : CGSize(width: 595, height: 842)
        let margin: CGFloat = 62
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: page)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, [kCGPDFContextTitle: title] as CFDictionary)
        else { return Data() }
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        var drawn = 0
        repeat {
            let container = NSTextContainer(size: CGSize(width: page.width - 2 * margin, height: page.height - 2 * margin))
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let glyphs = layout.glyphRange(for: container)
            context.beginPDFPage(nil)
            context.saveGState()
            context.translateBy(x: 0, y: page.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            layout.drawBackground(forGlyphRange: glyphs, at: CGPoint(x: margin, y: margin))
            layout.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: margin, y: margin))
            NSGraphicsContext.restoreGraphicsState()
            context.restoreGState()
            context.endPDFPage()
            guard glyphs.length > 0 else { break }
            drawn = NSMaxRange(glyphs)
        } while drawn < layout.numberOfGlyphs
        context.closePDF()
        return data as Data
    }

    // MARK: - Pasteboard

    /// Put text on the pasteboard twice: as written, for editors and chat, and as rich text for mail and documents.
    @MainActor @discardableResult
    static func copy(_ plain: String, rich: NSAttributedString, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        let rtf = rich.rtf(from: NSRange(location: 0, length: rich.length))
        pasteboard.declareTypes(rtf == nil ? [.string] : [.string, .rtf], owner: nil)
        if let rtf { pasteboard.setData(rtf, forType: .rtf) }
        return pasteboard.setString(plain, forType: .string)
    }
}

/// Copy, save or share the whole open meeting.
struct ExportMenu: View {
    let library: MeetingLibrary
    let meeting: LocalMeeting

    private var export: MeetingExport? {
        guard !library.isLive, let document = library.document else { return nil }
        let export = MeetingExport(meeting: meeting, document: document)
        return export.isEmpty ? nil : export
    }

    var body: some View {
        Menu {
            Button("Copy Summary and Transcript") {
                guard let export else { return }
                library.copied = MeetingExport.copy(export.markdown, rich: export.rich, to: .general)
            }
            Divider()
            Button("Save as Markdown…") { save("md") }
            Button("Save as PDF…") { save("pdf") }
            Divider()
            Button("Share…") { share() }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(export == nil)
        .help("Copy, save or share this meeting").accessibilityLabel("Export meeting")
    }

    private func save(_ kind: String) {
        guard let export, let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(export.fileName).\(kind)"
        panel.allowedContentTypes = [kind == "pdf" ? .pdf : UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        let owner = library
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                do {
                    let data = kind == "pdf" ? MeetingExport.pdf(export.rich, title: export.title) : Data(export.markdown.utf8)
                    guard !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
                    try data.write(to: url)
                } catch {
                    owner.failure = "Couldn’t save the export. \(error.localizedDescription)"
                }
            }
        }
    }

    private func share() {
        guard let export, let window = NSApp.keyWindow, let view = window.contentView else { return }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        NSSharingServicePicker(items: [export.rich])
            .show(relativeTo: NSRect(x: point.x, y: point.y, width: 1, height: 1), of: view, preferredEdge: .minY)
    }
}
