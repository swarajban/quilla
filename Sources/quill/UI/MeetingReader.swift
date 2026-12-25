import SwiftUI

struct MeetingReader: View {
    @Bindable var library: MeetingLibrary
    let meeting: LocalMeeting
    private var player: MeetingPlayer { library.player }
    @State private var follow = true
    @State private var continuation: LocalMeeting?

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
                        HStack(spacing: 16) {
                            recoverButton
                            Button("Show local files in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting(meeting.recoveryFiles)
                            }.buttonStyle(.link).pointingHand()
                        }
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
                } else if !meeting.interrupted, live == nil, let draft = SummaryDrafts.shared.draft(for: meeting.id) {
                    ReaderDraft(text: draft)
                } else if !meeting.interrupted, live == nil, !processing, let document, !document.previousRevision,
                          document.summary.isEmpty, let source = document.transcript, !source.segments.isEmpty {
                    ReaderGenerate(library: library, dir: meeting.id, revision: source.recordingRevision)
                        .id(meeting.id)
                } else if let document, !document.summary.isEmpty {
                    Summary(markdown: document.summary, landing: library.landing?.kind == .summary ? library.landing : nil)
                } else if document == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("Opening meeting")
                } else {
                    missing
                }
                if live == nil, player.dir == meeting.id, player.available {
                    PlayerBar(player: player)
                }
            }
            .padding(.horizontal, inset)
            .frame(maxWidth: 822, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: transcript) { library.copied = false }
        .onChange(of: library.focusFind) { if library.focusFind { library.showNotes = false } }
        .onChange(of: library.isLive) { follow = true; library.copied = false }
        .task(id: library.isLive) { await player.load(library.isLive ? nil : meeting.id) }
        .onChange(of: segments, initial: true) { player.segments = library.isLive ? [] : segments }
        .onDisappear { player.unload(meeting.id) }
    }

    @ViewBuilder
    private var recoverButton: some View {
        if case .interrupted(let marker) = meeting.capture, !library.readOnly {
            Button(library.recovering == meeting.id ? "Recovering…" :
                    (marker.leg == 0 ? "Recover recording" : "Recover continuation…")) {
                if marker.leg == 0 { library.recoverInterrupted(meeting) }
                else { continuation = meeting }
            }
            .disabled(library.recovering != nil || library.isLive || library.starting)
            .pointingHand().help("Recover on this Mac. No original audio is changed or sent.")
            .confirmationDialog("Recover this continuation as a separate meeting?", isPresented: Binding(
                get: { continuation != nil }, set: { if !$0 { continuation = nil } }
            ), presenting: continuation) { selected in
                Button("Copy resumed audio") { library.recoverInterrupted(selected) }
            } message: { _ in
                Text("Only audio from the interrupted continuation will be copied. The original meeting, its transcript and notes stay unchanged. Nothing is sent.")
            }
        }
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
            ReaderTitle(library: library, meeting: meeting, editable: live == nil && !library.readOnly)
            if live == nil, let notice = document?.transcript?.partialNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Color.rust)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 17) {
                Text(meeting.time)
                if live == nil && !meeting.interrupted { Label(meeting.length, systemImage: "clock") }
                if meeting.meet { Label("Google Meet", systemImage: "video") }
                ReaderPeople(dir: meeting.id, spacing: 17)
                if live == nil {
                    ReaderSync(dir: meeting.id, stamp: (processing ? 1 : 0) + (document?.summary.count ?? 0), spacing: 17)
                }
                if live != nil { Label("Mic + system audio", systemImage: "waveform") }
                if processing {
                    Label("Processing", systemImage: "hourglass")
                }
            }.font(.system(size: 13)).foregroundStyle(Color.muted).lineLimit(1)
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            actionRow
            actionRow.labelStyle(.iconOnly)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 14) {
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
                    .help("Live transcript").accessibilityLabel("Live transcript")
                if live?.stream != nil {
                    Button(follow ? "Following live" : "Follow live",
                           systemImage: follow ? "checkmark.circle.fill" : "arrow.down.circle") {
                        follow.toggle()
                    }
                    .foregroundStyle(follow ? Color.sage : Color.muted)
                    .pointingHand()
                    .help("Scroll to the latest words as they arrive")
                    .accessibilityLabel("Follow live").accessibilityValue(follow ? "On" : "Off").accessibilityAddTraits(.isToggle)
                }
            }
            Spacer(minLength: 0)
            if live == nil { ExportMenu(library: library, meeting: meeting) }
            if !meeting.interrupted && document?.transcript?.meetTrackCount != nil && document?.previousRevision == false
                && library.live == nil && !library.starting && !library.readOnly {
                Button("Speakers", systemImage: "person.2") { library.review(meeting.id) }
                    .pointingHand().help("Review Google Meet speaker names")
                    .accessibilityLabel("Review Google Meet speaker names")
            }
            AskButton().labelStyle(.iconOnly)
            Button(library.copied ? "Copied" : "Copy", systemImage: library.copied ? "checkmark" : "doc.on.doc") {
                library.copyContent()
            }
            .task(id: library.copied) {
                guard library.copied else { return }
                AccessibilityNotification.Announcement("Copied").post()
                try? await Task.sleep(for: .seconds(1.6))
                library.copied = false
            }
            .pointingHand().disabled(transcript ? segments.isEmpty : document?.summary.isEmpty != false)
            .help(transcript ? "Copy full transcript (⇧⌘C)" : "Copy summary (⇧⌘C)")
            .accessibilityLabel(transcript ? "Copy full transcript" : "Copy summary")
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
            if segments.isEmpty {
                missing
            } else {
                TranscriptTurns(library: library, segments: segments, following: live != nil && follow,
                                audible: live == nil && player.dir == meeting.id && player.available)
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
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                Image(systemName: transcript ? "waveform" : "text.alignleft").font(.title).accessibilityHidden(true)
            }
            Text(message).font(.system(size: 20, weight: .medium, design: .serif))
            if live == nil && !processing && !meeting.interrupted {
                ReaderNextStep(library: library, meeting: meeting, transcript: transcript)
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
        .help(name).accessibilityLabel(name)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// The summary, opened at the words a search found when it was opened from a search result.
private struct Summary: View {
    let markdown: String
    let landing: LibraryHit?

    var body: some View {
        let characters = Array(landing?.snippet ?? "")
        let marks = (landing?.ranges ?? []).filter { $0.upperBound <= characters.count }.map { String(characters[$0]) }
        let text = MarkdownText(markdown: markdown, redundantTitle: "Summary", marks: marks)
        ScrollViewReader { proxy in
            ScrollView {
                text.padding(.top, 24).padding(.bottom, 50)
            }
            .onChange(of: landing, initial: true) {
                if let block = Markdown.first(holding: marks, in: text.blocks) { proxy.scrollTo(block, anchor: .center) }
            }
        }
    }
}
