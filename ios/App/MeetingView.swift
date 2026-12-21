import SwiftUI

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
    @State private var following = true
    @FocusState private var editingTitle: Bool
    private var meeting: Meeting { recorder.meeting }

    var body: some View {
        VStack(spacing: 0) {
            if recorder.phase == .idle { review } else { capture }
        }
        .disabled(work != nil)
        .onChange(of: meeting.title) { _, _ in recorder.checkpoint() }
        .confirmationDialog("Delete this local draft?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Delete draft", role: .destructive) { close(.discard) }
        }
    }

    private var capture: some View {
        VStack(spacing: 18) {
            HStack(spacing: 10) {
                if recorder.phase == .live {
                    Circle().fill(.red).frame(width: 11, height: 11)
                    Text("Recording").font(.headline)
                } else {
                    ProgressView()
                    Text(recorder.phase == .connecting ? "Connecting…" : "Finishing…")
                }
                Spacer()
                Text(Meeting.clock(recorder.elapsed)).monospacedDigit().font(.headline)
            }
            if recorder.storageError { Warning(text: "Draft not saved. Keep this screen open.") }
            if recorder.phase == .live {
                switch recorder.link {
                case .reconnecting:
                    Warning(text: "Offline or disconnected. Reconnecting… Only the last 30 seconds can be replayed. Stopping discards unsent audio.")
                case .buffering, .catchingUp:
                    Warning(text: "Catching up. Wait before stopping to include buffered speech.")
                case .rotating:
                    ProgressView("Renewing transcription…")
                case .streaming:
                    if meeting.mayHaveGaps == true {
                        Warning(text: "Some words may be missing after an interruption.")
                    }
                }
            }
            HStack {
                Text("Live transcript").font(.title2.bold())
                Spacer()
                Button(following ? "Pause scroll" : "Follow live") { following.toggle() }
                    .font(.subheadline)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    if meeting.hasText {
                        Text(meeting.annotatedTranscript)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineSpacing(6)
                            .textSelection(.enabled)
                            .padding()
                    } else {
                        VStack(spacing: 14) {
                            Image(systemName: "waveform").font(.largeTitle).foregroundStyle(Color.pine)
                            Text(recorder.phase == .connecting ? "Waiting for a secure connection" : "Speech will appear here")
                                .foregroundStyle(.secondary)
                        }.padding(.top, 48).padding(.horizontal)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .background(Color.card, in: RoundedRectangle(cornerRadius: 22))
                .onChange(of: meeting.transcript) { _, _ in
                    if following { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: following) { _, follow in
                    if follow { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            if recorder.phase == .connecting {
                Button("Cancel") { recorder.stop(); close(.keep) }.buttonStyle(.bordered)
            } else {
                PrimaryAction(title: recorder.phase == .live ? "Stop recording" : "Finishing transcript",
                              icon: "stop.fill", tint: .red) { recorder.stop() }
                    .disabled(recorder.phase != .live)
            }
        }.padding(20)
    }

    private var review: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Meetings", systemImage: "chevron.left") { close(.keep) }
                Spacer()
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
                    Text("\(meeting.duration)  ·  \(meeting.startedAt.formatted())")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if recorder.storageError {
                        Warning(text: "Local save failed. Keep this screen open and save to your library.")
                    }
                    if let notice = recorder.notice {
                        Warning(text: notice)
                    } else if meeting.interrupted {
                        Warning(text: "Recording was interrupted. The last words may be missing.")
                    } else if meeting.mayHaveGaps == true {
                        Warning(text: "Some words may be missing after an interruption.")
                    }
                    if meeting.summary == nil {
                        if hasKey {
                            Text("Ask everyone first. Audio streams to xAI, even when locked. Up to 30 seconds stay in memory for reconnects.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button(meeting.durationMs > 0 ? "Continue recording" : "Try again", systemImage: "mic") {
                                error = nil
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
                        Text(summary).textSelection(.enabled).lineSpacing(4)
                    }
                    Text("Transcript").font(.title3.bold())
                    Text(meeting.hasText ? meeting.annotatedTranscript : "No speech was transcribed.")
                        .lineSpacing(5).textSelection(.enabled)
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
                    PrimaryAction(title: work == .sync ? "Saving…" : meeting.syncPending == true ? "Retry save to library" : "Save to library", icon: "icloud.and.arrow.up") {
                        perform(.sync, library: library)
                    }.disabled(meeting.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(.horizontal, 20).padding(.bottom, 12)
        }
    }

    private func perform(_ action: Work, library: Library) {
        guard work == nil else { return }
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
