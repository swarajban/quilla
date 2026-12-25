import SwiftUI

struct MeetingReader: View {
    @Bindable var library: MeetingLibrary
    let meeting: LocalMeeting
    @State private var follow = true

    private var live: MeetingLibrary.Live? { library.isLive ? library.live : nil }
    private var document: LocalMeeting.Document? { library.document }
    private var processing: Bool { !meeting.interrupted && library.processing.contains(meeting.id.lastPathComponent) }
    private var transcript: Bool { library.transcriptVisible }
    private var notes: Bool { library.showNotes }
    private var segments: [Transcript.Segment] { library.segments }

    var body: some View {
        GeometryReader { geometry in
            let inset = max(26, min(64, (geometry.size.width - 540) / 4))
            VStack(alignment: .leading, spacing: 0) {
                heading
                    .padding(.top, geometry.size.height < 620 ? 10 : 27)
                actions.padding(.top, geometry.size.height < 620 ? 14 : 26)
                Divider()
                if meeting.interrupted {
                    VStack(alignment: .leading, spacing: 7) {
                        Label("Recording interrupted", systemImage: "exclamationmark.triangle").fontWeight(.semibold)
                        Text("Audio may be incomplete. Any notes or transcript shown here are from before the interruption.")
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Show local files in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting(meeting.recoveryFiles)
                        }.buttonStyle(.link).pointingHand()
                    }
                    .foregroundStyle(Color.rust).padding(.vertical, 12)
                } else if live == nil, document?.previousRevision == true {
                    Text("Showing the previous version. The resumed recording hasn’t finished processing.")
                        .foregroundStyle(Color.rust).padding(.top, 12)
                }
                if notes {
                    NotesPane(dir: meeting.id, editable: !library.readOnly).padding(.leading, 8 - inset).padding(.top, 8)
                } else if transcript {
                    transcriptView
                } else if let document, !document.summary.isEmpty {
                    ScrollView {
                        Summary(markdown: document.summary)
                            .padding(.top, 24).padding(.bottom, 50)
                    }
                } else if document == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    missing
                }
            }
            .padding(.horizontal, inset)
            .frame(maxWidth: 822, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: transcript) { library.copied = false }
        .onChange(of: library.focusFind) { if library.focusFind { library.showNotes = false } }
        .onChange(of: library.isLive) { follow = true; library.copied = false }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                if let live {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("RECORDING").tracking(1.4)
                    Text(live.elapsed).monospacedDigit()
                } else {
                    Text(meeting.started.formatted(date: .complete, time: .omitted).uppercased())
                        .tracking(1.15)
                }
                Spacer()
                if !meeting.interrupted && library.resumable == meeting.id && !library.starting {
                    Button("Resume", systemImage: "play.fill", action: library.resume)
                        .pointingHand().help("Continue this meeting in the same folder")
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([meeting.id])
                } label: {
                    Image(systemName: "folder").font(.system(size: 14))
                }.pointingHand().foregroundStyle(Color.muted).accessibilityLabel("Show in Finder").help("Show in Finder")
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.rust)
            .buttonStyle(.plain)
            Text(meeting.title)
                .font(.system(size: 37, weight: .semibold, design: .serif))
                .lineLimit(2).minimumScaleFactor(0.7).textSelection(.enabled)
            HStack(spacing: 17) {
                Text(meeting.time)
                if live == nil && !meeting.interrupted { Label(meeting.length, systemImage: "clock") }
                if meeting.meet { Label("Google Meet", systemImage: "video") }
                if live != nil { Label("Mic + system audio", systemImage: "waveform") }
                if processing {
                    Label("Processing", systemImage: "hourglass")
                }
            }.font(.system(size: 13)).foregroundStyle(Color.muted).lineLimit(1)
        }
    }

    private var actions: some View {
        HStack(spacing: 22) {
            if live == nil {
                ReaderTab(name: "Summary", symbol: "text.alignleft", current: !transcript && !notes) {
                    library.showTranscript = false
                    library.showNotes = false
                }
                ReaderTab(name: "Transcript", symbol: "waveform", current: transcript && !notes) {
                    library.showTranscript = true
                    library.showNotes = false
                }
                ReaderTab(name: "Notes", symbol: "square.and.pencil", current: notes) { library.showNotes = true }
                    .help("Your own notes for this meeting")
            } else {
                Label("Live transcript", systemImage: "waveform")
                    .foregroundStyle(Color.rust).fontWeight(.semibold)
                if live?.stream != nil {
                    Button(follow ? "Following live" : "Follow live",
                           systemImage: follow ? "checkmark.circle.fill" : "arrow.down.circle") {
                        follow.toggle()
                    }
                    .foregroundStyle(follow ? Color.sage : Color.muted)
                    .pointingHand()
                    .help("Scroll to the latest words as they arrive")
                }
            }
            Spacer(minLength: 0)
            if !meeting.interrupted && document?.transcript?.meetTrackCount != nil && document?.previousRevision == false
                && library.live == nil && !library.starting && !library.readOnly {
                Button("Speakers", systemImage: "person.2") { library.review(meeting.id) }
                    .pointingHand().help("Review Google Meet speaker names")
            }
            Button(library.copied ? "Copied" : "Copy", systemImage: library.copied ? "checkmark" : "doc.on.doc") {
                library.copyContent()
            }
            .task(id: library.copied) {
                guard library.copied else { return }
                try? await Task.sleep(for: .seconds(1.6))
                library.copied = false
            }
            .pointingHand().disabled(transcript ? segments.isEmpty : document?.summary.isEmpty != false)
            .help(transcript ? "Copy full transcript (⇧⌘C)" : "Copy summary (⇧⌘C)")
            .opacity(notes ? 0 : 1).allowsHitTesting(!notes).accessibilityHidden(notes)
        }
        .buttonStyle(.plain).foregroundStyle(Color.muted).lineLimit(1).frame(height: 44)
    }

    private var transcriptView: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let live, live.quiet || live.stream != "live" {
                let status = live.quiet ? "Quiet for a while. Recording stops after five minutes of silence."
                    : live.stream.map { "Live transcription: \($0)" } ?? "Live transcription is off for this recording."
                Text(status).foregroundStyle(Color.rust).padding(.top, 14)
            }
            SearchBox(prompt: "Find words or a speaker", text: $library.find, shortcut: "⌘F", focus: $library.focusFind)
                .padding(.vertical, 16)
                .onChange(of: library.find) { if !library.find.isEmpty { library.showTranscript = true } }
            if segments.isEmpty {
                missing
            } else {
                Turns(segments: segments, term: library.find, following: live != nil && follow)
            }
        }
    }

    private var missing: some View {
        let message: String = {
            if let live {
                return live.stream == nil ? "Recording audio" : "Waiting for speech…"
            }
            if processing { return "Processing this meeting…" }
            if library.failed.contains(meeting.id.lastPathComponent) { return "Transcription failed" }
            if transcript, document?.transcript != nil { return "No speech found" }
            return transcript ? "No transcript available" : "No summary available"
        }()
        return VStack(spacing: 12) {
            if processing && live == nil {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: transcript ? "waveform" : "text.alignleft").font(.title)
            }
            Text(message).font(.system(size: 20, weight: .medium, design: .serif))
            if live == nil && !processing && !meeting.interrupted {
                Button("Show recording in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([meeting.id])
                }.buttonStyle(.link).pointingHand()
            }
        }.foregroundStyle(Color.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ReaderTab: View {
    let name: String
    let symbol: String
    let current: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(name, systemImage: symbol)
                .fontWeight(current ? .semibold : .medium)
                .frame(height: 44)
                .foregroundStyle(current ? Color.rust : hovered ? Color.type : Color.muted)
                .overlay(alignment: .bottom) { if current { Color.rust.frame(height: 2) } }
                .padding(.horizontal, 7)
                .background {
                    RoundedRectangle(cornerRadius: 7)
                        .fill((current ? Color.rust : Color.muted).opacity(hovered ? 0.16 : 0))
                        .padding(.vertical, 6)
                }
                .contentShape(Rectangle())
        }
        .pointingHand().onHover { hovered = $0 }
        .padding(.horizontal, -7)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

private struct Summary: View {
    let markdown: String

    var body: some View {
        let lines = markdown.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        VStack(alignment: .leading, spacing: 12) {
            ForEach(lines.indices, id: \.self) { index in
                let line = lines[index]
                if line.hasPrefix("#") {
                    let title = line.drop(while: { $0 == "#" || $0 == " " })
                    if index != 0 || title.lowercased() != "summary" {
                        Text(title).font(.system(size: 24, weight: .semibold, design: .serif))
                            .padding(.top, index == 0 ? 0 : 15)
                    }
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("•").foregroundStyle(Color.rust)
                        prose(String(line.dropFirst(2)))
                    }
                } else {
                    prose(line)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 16)).lineSpacing(6).textSelection(.enabled)
    }

    private func prose(_ line: String) -> Text {
        var result = AttributedString()
        for (index, part) in line.components(separatedBy: "**").enumerated() {
            var text = AttributedString(part)
            if !index.isMultiple(of: 2) { text.font = .system(size: 16, weight: .semibold) }
            result += text
        }
        return Text(result)
    }
}

private struct Turns: View {
    let segments: [Transcript.Segment]
    let term: String
    let following: Bool

    var body: some View {
        let query = term.trimmingCharacters(in: .whitespaces)
        let results = query.isEmpty ? segments : segments.filter { $0.matches(query) }
        if results.isEmpty {
            Text("No matching turns").foregroundStyle(Color.muted).padding(.top)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 21) {
                        ForEach(results.indices, id: \.self) { index in
                            let segment = results[index]
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    highlighted(segment.displayName, query)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(segment.speaker == "me" ? Color.rust : Color.sage)
                                    Text(Transcript.clock(segment.start_ms))
                                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.muted)
                                }
                                highlighted(segment.text, query).font(.system(size: 16)).lineSpacing(5)
                            }.textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }.padding(.top, 6)
                }
                .id(query)
                .onChange(of: following && query.isEmpty ? results.last : nil, initial: true) {
                    if following && query.isEmpty { proxy.scrollTo("latest", anchor: .bottom) }
                }
            }
        }
    }

    private func highlighted(_ line: String, _ query: String) -> Text {
        guard !query.isEmpty else { return Text(line) }
        var text = AttributedString(line)
        var start = text.startIndex
        while let range = text[start...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]),
              range.upperBound > start {
            text[range].backgroundColor = Color.yellow.opacity(0.35)
            start = range.upperBound
        }
        return Text(text)
    }
}
