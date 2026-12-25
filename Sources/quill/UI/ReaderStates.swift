import SwiftUI

/// What the reader says, and offers, when a finished meeting has no
/// transcript or no summary to show. The state comes from the engine's own
/// read-only check and the only action is its single per-meeting entry point,
/// so the reader never decides policy itself.
struct ReaderNextStep: View {
    let library: MeetingLibrary
    let meeting: LocalMeeting
    /// The transcript tab is showing, not the summary.
    let transcript: Bool
    @State private var plan: Plan?
    @State private var confirming: MeetingPolicy.Ask?
    @State private var problem: String?

    struct Plan: Equatable {
        enum Action: Equatable {
            case none
            /// Send the audio to the configured engine.
            case transcribe(retry: Bool)
            /// The same, after the person confirms what is sent and to whom.
            case confirm(MeetingPolicy.Ask)
        }

        var detail: String
        var action = Action.none
    }

    /// The sentence and the action for one meeting. `summaryRefusal` is why
    /// its text may not go to the summary provider, when it may not.
    nonisolated static func plan(work: MeetingWork.State, failed: Bool, transcript: Bool, summaryRefusal: String?) -> Plan {
        switch work {
        case .untranscribed(nil):
            return Plan(detail: failed ? "The audio is safe on this Mac. Check your connection and transcription settings, then try again."
                        : "The audio is on this Mac and has not been transcribed.", action: .transcribe(retry: failed))
        case .untranscribed(.consent(let ask)):
            return Plan(detail: "This meeting was recorded before Quilla remembered where each recording may be sent, so it asks first.",
                        action: .confirm(ask))
        case .transcribed where transcript:
            return Plan(detail: "The recording was transcribed and no words were found in it.")
        case .transcribed:
            return Plan(detail: summaryRefusal ?? "No summary was written for this meeting. Its transcript is in the Transcript tab.")
        case .interrupted, .unreadable, .recordOnly, .untranscribed:
            return Plan(detail: MeetingWork.Refused(state: work).errorDescription ?? "")
        }
    }

    /// Ask the engine, off the main thread, what state the meeting is in. Reads only.
    nonisolated static func read(_ dir: URL, failed: Bool, transcript: Bool) async -> Plan {
        var refusal: String?
        if !Config.summaryEnabled() {
            refusal = "Summaries are off in Settings."
        } else if case .refused(let reason) = MeetingPolicy.decide(.text, for: dir, provider: Config.summaryDestination().rawValue) {
            refusal = reason.errorDescription
        }
        return plan(work: MeetingWork.state(of: dir), failed: failed, transcript: transcript, summaryRefusal: refusal)
    }

    var body: some View {
        let name = meeting.id.lastPathComponent
        let failed = library.failed.contains(name)
        VStack(spacing: 12) {
            if let plan {
                Text(problem ?? plan.detail).font(.system(size: 14)).lineSpacing(3)
                    .foregroundStyle(problem == nil ? Color.muted : Color.rust)
                    .multilineTextAlignment(.center).frame(maxWidth: 440).fixedSize(horizontal: false, vertical: true)
                switch plan.action {
                case .none:
                    EmptyView()
                case .transcribe(let retry):
                    Button(retry ? "Try Again" : "Transcribe") { transcribe() }
                        .buttonStyle(.borderedProminent).pointingHand().disabled(library.readOnly)
                case .confirm(let ask):
                    Button("Transcribe…") { confirming = ask }
                        .buttonStyle(.borderedProminent).pointingHand().disabled(library.readOnly)
                }
            }
            Button("Show recording in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([meeting.id])
            }.buttonStyle(.link).pointingHand()
        }
        .task(id: failed) { plan = await Self.read(meeting.id, failed: failed, transcript: transcript) }
        .confirmationDialog("Transcribe this meeting?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { ask in
            Button("Transcribe") {
                do {
                    try MeetingPolicy.grant(ask)
                    transcribe()
                } catch {
                    problem = error.localizedDescription
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(ask.message)
        }
    }

    private func transcribe() {
        guard let request = library.transcribe else {
            problem = "Transcription isn’t available in this window."
            return
        }
        problem = nil
        let dir = meeting.id
        Task {
            do {
                try await request(dir)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
