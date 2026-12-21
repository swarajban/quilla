import SwiftUI
import UniformTypeIdentifiers

struct MeetSpeakerEditor: View {
    @Observable
    final class Review {
        var edits: MeetSpeakers
        init(_ transcript: Transcript) { edits = MeetSpeakers(transcript) }
    }

    let review: Review
    let folder: String
    @State private var suggestions: [MeetTranscript.Target: MeetTranscript.Suggestion] = [:]
    @State private var expanded = Set<Int>()
    @State private var status = "Optional: download this call’s Meet transcript as plain text in Google Docs."

    static func review(_ transcript: Transcript, in dir: URL) -> MeetSpeakers? {
        let review = Review(transcript)
        let editor = Self(review: review, folder: dir.lastPathComponent)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.title = "Name Meet speakers"
        panel.contentView = NSHostingView(rootView: editor)
        panel.contentMinSize = NSSize(width: 500, height: 400)
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        defer { panel.orderOut(nil) }
        return NSApp.runModal(for: panel) == .OK ? review.edits : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(folder).font(.headline).lineLimit(1)
            Text("Check the quotes before naming a voice. Separate turns that don’t belong. Leave a name blank to keep it anonymous.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Import Meet .txt…", action: importTranscript).pointingHand()
                Text(status).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if review.edits.groups.isEmpty {
                ContentUnavailableView("No remote speech", systemImage: "waveform")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(review.edits.groups) { group in
                            voice(group)
                            Divider()
                        }
                    }.padding(.horizontal, 12)
                }.background(.background, in: RoundedRectangle(cornerRadius: 10))
            }
            Text("Saves transcript names locally and to the library if sync is enabled. The imported file stays local. Summaries aren’t rewritten.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { NSApp.stopModal(withCode: .cancel) }.pointingHand().keyboardShortcut(.cancelAction)
                Button("Save names") {
                    do {
                        _ = try review.edits.edited()
                        NSApp.stopModal(withCode: .OK)
                    } catch {
                        status = error.localizedDescription
                    }
                }.pointingHand().keyboardShortcut(.defaultAction).disabled(review.edits.groups.isEmpty)
            }
        }.padding(20)
    }

    private func voice(_ group: MeetSpeakers.Group) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if group.id == 0 {
                Text("Unidentified turns · name individually").bold()
            } else {
                HStack {
                    Text(Transcript.remote(group.id)).bold()
                    nameField(.voice(group.id))
                }
                if let sample = suggestions[.voice(group.id)]?.turn ??
                    group.turns.first(where: { review.edits.exceptions[$0] == nil }) {
                    quote(sample).lineLimit(2)
                }
            }
            let open = expanded.contains(group.id)
            let count = group.turns.count
            Button(count == 1 ? "Review 1 turn" : "Review \(count) turns",
                   systemImage: open ? "chevron.down" : "chevron.right") {
                if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
            }.buttonStyle(.link).pointingHand()
            if open {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(group.turns, id: \.self) { i in
                        quote(i)
                        HStack {
                            if review.edits.exceptions[i] != nil {
                                nameField(.turn(i))
                                if group.id != 0 {
                                    Button("Rejoin voice") { review.edits.exceptions[i] = nil }.pointingHand()
                                }
                            } else {
                                Button("Separate this turn") { review.edits.exceptions[i] = "" }.pointingHand()
                            }
                        }
                    }
                }.padding(.vertical, 6)
            }
        }.padding(.vertical, 8)
    }

    private func quote(_ i: Int) -> some View {
        let turn = review.edits.original.segments[i]
        return Text("\(Transcript.clock(turn.start_ms))  \(turn.text)").foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func nameField(_ target: MeetTranscript.Target) -> some View {
        let name = Binding<String>(get: {
            switch target {
            case .voice(let n): review.edits.names[n] ?? ""
            case .turn(let i): review.edits.exceptions[i] ?? ""
            }
        }, set: { value in
            switch target {
            case .voice(let n): review.edits.names[n] = value
            case .turn(let i): review.edits.exceptions[i] = value
            }
        })
        TextField("Name", text: name).textFieldStyle(.roundedBorder)
        if let suggestion = suggestions[target], suggestion.name != name.wrappedValue {
            Button("Use \(suggestion.name)") { name.wrappedValue = suggestion.name }.pointingHand().lineLimit(1)
        }
    }

    private func importTranscript() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.message = "Select the plain-text Google Docs export for this call. Only confirmed names are saved."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        suggestions = [:]
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= 2_000_000,
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            status = "Choose a UTF-8 plain-text file up to 2 MB."
            return
        }
        suggestions = MeetTranscript.suggestions(export: text, for: review.edits.original)
        status = suggestions.isEmpty
            ? "No clear match. Check the file and its timestamps, or type names yourself."
            : "Suggestions only. Check each match, then choose Use to accept."
    }
}
