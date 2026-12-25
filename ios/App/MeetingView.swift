import SwiftUI
import AVFAudio

@MainActor
struct MeetingView: View {
    enum Result { case saved, keep, discard }
    enum Work { case summary, sync }

    @Bindable var recorder: Recorder
    let hasKey: Bool
    let library: Library?
    let settings: () -> Void
    let close: (Result) -> Void
    @State private var work: Work?
    @State private var error: String?
    @State private var confirmingDiscard = false
    @FocusState private var editingTitle: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var permissionRestored = false
    private var meeting: Meeting { recorder.meeting }

    var body: some View {
        VStack(spacing: 0) {
            if recorder.phase == .idle {
                review
            } else {
                LiveCapture(recorder: recorder) { close(.keep) }
            }
        }
        .disabled(work != nil)
        .onChange(of: meeting.title) { _, _ in recorder.checkpoint() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && recorder.microphoneDenied {
                permissionRestored = AVAudioApplication.shared.recordPermission == .granted
            }
        }
        .confirmationDialog("Delete this local draft?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Delete draft", role: .destructive) { close(.discard) }
        }
    }

    private var review: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Meetings", systemImage: "chevron.left") { close(.keep) }
                Spacer()
                if meeting.hasText || meeting.summary != nil {
                    Menu {
                        if let summary = meeting.summary {
                            ShareLink(item: summary) { Label("Share summary", systemImage: "doc.text") }
                        }
                        if meeting.hasText {
                            ShareLink(item: meeting.annotatedTranscript) {
                                Label("Share transcript", systemImage: "text.quote")
                            }
                        }
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                    }
                }
                Menu {
                    Button("Settings", systemImage: "gearshape", action: settings)
                    Button("Delete draft", systemImage: "trash", role: .destructive) { confirmingDiscard = true }
                } label: {
                    Label("Options", systemImage: "ellipsis.circle").labelStyle(.iconOnly).font(.title2)
                }
            }.padding(.horizontal, 20).padding(.vertical, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    TextField("Meeting title", text: $recorder.meeting.title, axis: .vertical)
                        .font(.system(.title, design: .serif).weight(.semibold))
                        .focused($editingTitle)
                    if library != nil, let issue = meeting.saveIssue {
                        Warning(text: issue)
                    }
                    Text("\(meeting.startedAt.meetingLabel)  ·  \(meeting.duration)")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if recorder.storageError {
                        Warning(text: "Local save failed. Keep this screen open and save to your library.")
                    }
                    if let notice = recorder.notice, !recorder.microphoneDenied || !permissionRestored {
                        Warning(text: notice)
                    } else if meeting.interrupted {
                        Warning(text: "Recording was interrupted. The last words may be missing.")
                    } else if meeting.mayHaveGaps == true {
                        Warning(text: "Some words may be missing after an interruption.")
                    }
                    if meeting.summary == nil {
                        if recorder.microphoneDenied && !permissionRestored {
                            Button("Open iPhone Settings", systemImage: "gearshape") {
                                UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                            }.buttonStyle(.bordered)
                        } else if hasKey {
                            Text("Ask everyone first. Audio streams to xAI, even when locked. Up to 30 seconds stay in memory for reconnects.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button(meeting.durationMs > 0 ? "Continue recording" : "Try again", systemImage: "mic") {
                                error = nil
                                permissionRestored = false
                                recorder.begin()
                            }.buttonStyle(.bordered)
                        } else {
                            Button("Set up xAI transcription", action: settings).buttonStyle(.bordered)
                        }
                    }
                    if let library {
                        if meeting.summary == nil && meeting.hasText {
                            Text("Optional: send the transcript to OpenAI through your library.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button(work == .summary ? "Summarizing…" : "Generate summary", systemImage: "sparkles") {
                                perform(.summary, library: library)
                            }.buttonStyle(.bordered)
                        }
                    } else {
                        Button("Connect to library", action: settings).buttonStyle(.bordered)
                    }
                    if let summary = meeting.summary {
                        Text("Summary").font(.title3.bold())
                        MeetingTextRows(text: summary, kind: .summary)
                    }
                    Text("Transcript").font(.title3.bold())
                    Group {
                        if meeting.hasText {
                            MeetingTextRows(text: meeting.annotatedTranscript, kind: .transcript)
                        } else {
                            Text("No speech was transcribed.").foregroundStyle(.secondary)
                        }
                    }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(Color.card, in: RoundedRectangle(cornerRadius: 18))
                }.padding(20)
            }.scrollDismissesKeyboard(.interactively)
            VStack(spacing: 10) {
                if let error { Warning(text: error) }
                if editingTitle {
                    Button("Done") { editingTitle = false }.buttonStyle(.bordered)
                } else if let library, meeting.hasText {
                    if let host = library.connection.base.host {
                        Text("Save text to \(host) and remove this local draft")
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    PrimaryAction(title: work == .sync ? "Saving…" : meeting.syncPending == true ? "Retry save to library" : "Save to library", icon: "icloud.and.arrow.up") {
                        perform(.sync, library: library)
                    }.disabled(meeting.saveIssue != nil)
                }
            }.padding(.horizontal, 20).padding(.bottom, 12)
        }
    }

    private func perform(_ action: Work, library: Library) {
        guard work == nil else { return }
        if action == .sync && meeting.saveIssue != nil { return }
        work = action
        error = nil
        if action == .sync { recorder.meeting.syncPending = true }
        recorder.checkpoint()
        Task {
            defer { work = nil }
            do {
                switch action {
                case .summary:
                    recorder.meeting.summary = try await library.summarize(meeting.annotatedTranscript)
                    recorder.checkpoint()
                case .sync:
                    try await library.save(meeting)
                    close(.saved)
                }
            } catch {
                let message = action == .summary
                    ? "Summary unavailable. You can still save the transcript."
                    : "Sync failed. Your draft is still here."
                self.error = message + " " + LibraryError.hint(for: error)
            }
        }
    }
}

struct MeetingTextRows: View {
    enum Kind { case summary, transcript }
    let text: String
    let kind: Kind
    var didUpdate: () -> Void = {}
    @State private var lines = [Substring]()
    @State private var revision = 0

    var body: some View {
        let displayed = lines
        LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(displayed.indices, id: \.self) { index in
                switch kind {
                case .summary: ReadingLine(text: String(displayed[index]))
                case .transcript: SpokenTurnView(line: displayed[index])
                }
            }
        }
        .task(id: text) {
            let result = await Self.split(text)
            guard !Task.isCancelled else { return }
            lines = result
            revision += 1
        }
        .onChange(of: revision) { _, _ in didUpdate() }
    }

    private nonisolated static func split(_ text: String) async -> [Substring] {
        text.split(whereSeparator: \.isNewline)
    }
}

struct SpokenTurnView: View {
    let line: Substring
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let turn = SpokenTurn(line)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        layout {
            if let time = turn.time {
                Text(time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("At \(time)")
            }
            VStack(alignment: .leading, spacing: 3) {
                if !turn.confirmed.isEmpty { Text(turn.confirmed) }
                if let provisional = turn.provisional {
                    Text(provisional).foregroundStyle(.secondary).italic()
                    Label("Unconfirmed", systemImage: "clock")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineSpacing(4)
            .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
