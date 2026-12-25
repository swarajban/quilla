import SwiftUI
import UniformTypeIdentifiers

struct MeetSpeakerEditor: View {
    @Observable
    final class Review {
        var edits: MeetSpeakers
        /// The names as they were when the editor opened, to put back.
        let initial: MeetSpeakers
        init(_ transcript: Transcript) {
            let speakers = MeetSpeakers(transcript)
            edits = speakers
            initial = speakers
        }

        var changed: Bool { edits.names != initial.names || edits.exceptions != initial.exceptions }

        func revert() {
            edits.names = initial.names
            edits.exceptions = initial.exceptions
        }
    }

    let review: Review
    let title: String
    /// Names from the meeting's calendar event, offered for the user to assign. Never assigned for them.
    var participants: [String] = []
    /// Plays a voice's sample so it can be recognised by ear. Nil when the meeting has no audio to play.
    var player: MeetingPlayer?
    @State private var suggestions: [MeetTranscript.Target: MeetTranscript.Suggestion] = [:]
    @State private var expanded = Set<Int>()
    @State private var status = "Optional: download this call’s Meet transcript as plain text in Google Docs."
    @State private var sampling: Int?
    @State private var listens = 0

    /// The names in a meeting folder's calendar context that could be a speaker's.
    static func participants(in dir: URL) -> [String] {
        Array((MeetingContext.read(in: dir)?.participants ?? []).filter(MeetSpeakers.valid).prefix(40))
    }

    /// What a voice said and for how long, to help tell voices apart.
    static func measure(_ turns: [Int], in transcript: Transcript) -> String {
        let seconds = turns.reduce(0) { $0 + max(0, transcript.segments[$1].end_ms - transcript.segments[$1].start_ms) } / 1000
        let time = seconds < 60 ? "\(seconds) sec" : "\(seconds / 60) min"
        return "\(turns.count == 1 ? "1 turn" : "\(turns.count) turns") · \(time)"
    }

    static func review(_ transcript: Transcript, in dir: URL, player: MeetingPlayer) -> MeetSpeakers? {
        let review = Review(transcript)
        let folder = dir.lastPathComponent
        let name = RecordingSession.name(from: folder).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let loading = Task { await player.load(dir) }
        let editor = Self(review: review, title: MeetingTitle.sidecar(in: dir)?.text ?? name ?? folder,
                          participants: participants(in: dir), player: player)
        let panel = editor.makePanel()
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        defer {
            panel.orderOut(nil)
            loading.cancel()
            player.unload(dir)
        }
        return NSApp.runModal(for: panel) == .OK ? review.edits : nil
    }

    func makePanel() -> NSPanel {
        let size = NSSize(width: 620, height: 560)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                            backing: .buffered, defer: false)
        panel.title = "Name Meet speakers"
        let host = NSHostingView(rootView: self)
        host.sizingOptions = []
        panel.contentView = host
        panel.setContentSize(size)
        return panel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).lineLimit(1)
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
                }
                .frame(minHeight: 0, maxHeight: .infinity)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
            }
            Text("Saves transcript names locally and to the library if sync is enabled. The imported file stays local. Summaries aren’t rewritten.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if review.changed {
                    Button("Revert All", systemImage: "arrow.uturn.backward") { review.revert() }
                        .pointingHand().help("Put every name back the way it was when this opened")
                }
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
            HStack {
                Button(count == 1 ? "Review 1 turn" : "Review \(count) turns",
                       systemImage: open ? "chevron.down" : "chevron.right") {
                    if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
                }.buttonStyle(.link).pointingHand()
                Text(Self.measure(group.turns, in: review.edits.original)).font(.callout).foregroundStyle(.secondary)
            }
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
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let player, player.available {
                let playing = sampling == i && player.playing
                Button { listen(to: i) } label: {
                    Image(systemName: playing ? "stop.circle.fill" : "play.circle").foregroundStyle(Color.rust)
                }
                .buttonStyle(.plain).pointingHand().disabled(player.held)
                .help(playing ? "Stop" : "Hear this turn").accessibilityLabel(playing ? "Stop" : "Hear this turn")
            }
            Text("\(Transcript.clock(turn.start_ms))  \(turn.text)").foregroundStyle(.secondary)
        }
    }

    /// Play one turn and stop at its end, or stop it if it is the one playing.
    private func listen(to i: Int) {
        guard let player else { return }
        if sampling == i, player.playing {
            listens += 1
            player.pause()
            sampling = nil
            return
        }
        let turn = review.edits.original.segments[i]
        sampling = i
        listens += 1
        let listen = listens
        player.play(from: Double(turn.start_ms) / 1000)
        let length = Double(max(1000, turn.end_ms - turn.start_ms)) / 1000 / Double(player.speed) + 0.4
        Task {
            try? await Task.sleep(for: .seconds(length))
            // Only the latest listen may stop playback: an earlier one's timer must not cut this one short.
            guard listens == listen else { return }
            player.pause()
            sampling = nil
        }
    }

    private func value(_ target: MeetTranscript.Target, in speakers: MeetSpeakers) -> String? {
        switch target {
        case .voice(let n): speakers.names[n]
        case .turn(let i): speakers.exceptions[i]
        }
    }

    @ViewBuilder
    private func nameField(_ target: MeetTranscript.Target) -> some View {
        let name = Binding<String>(get: {
            value(target, in: review.edits) ?? ""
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
        let taken = Set((Array(review.edits.names.values) + Array(review.edits.exceptions.values)).map { $0.lowercased() })
        let free = participants.filter { !taken.contains($0.lowercased()) }
        if !free.isEmpty {
            Menu {
                ForEach(free, id: \.self) { person in
                    Button(person) { name.wrappedValue = person }
                }
            } label: {
                Image(systemName: "person.crop.circle.badge.plus")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().pointingHand()
            .help("Choose from the people invited to this meeting").accessibilityLabel("Choose a participant")
        }
        if let before = value(target, in: review.initial), before != name.wrappedValue {
            Button { name.wrappedValue = before } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.plain).pointingHand().foregroundStyle(.secondary)
                .help(before.isEmpty ? "Clear this name again" : "Put back “\(before)”")
                .accessibilityLabel(before.isEmpty ? "Clear this name again" : "Put back \(before)")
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
