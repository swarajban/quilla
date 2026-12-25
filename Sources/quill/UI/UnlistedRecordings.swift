import SwiftUI

/// The sheet behind "N recordings aren’t listed": folders with audio that never got their details.
struct UnlistedRecordings: View {
    @Bindable var library: MeetingLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Recordings that aren’t in your library")
                .font(.system(size: 20, weight: .semibold, design: .serif))
                .accessibilityAddTraits(.isHeader)
            Text("These folders have audio but no meeting details, usually because a recording was cut off before it finished. Adding one writes the missing details beside the audio and, when live transcription had saved words, a transcript from them. The audio is not changed and nothing is sent anywhere.")
                .font(.system(size: 13)).foregroundStyle(Color.muted).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if let message = library.recoveryFailure {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(Color.rust)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(library.unlisted, id: \.dir) { candidate in
                        row(candidate)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 300)
            HStack {
                Spacer()
                Button("Done") { library.showingUnlisted = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 560)
        .background(Color.paper).foregroundStyle(Color.type).tint(Color.rust)
    }

    private func row(_ candidate: MeetingRecovery.Candidate) -> some View {
        let busy = library.recovering == candidate.dir
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.started.formatted(date: .abbreviated, time: .shortened)).fontWeight(.medium)
                Text(Self.detail(candidate)).font(.system(size: 12)).foregroundStyle(Color.muted)
                Text(candidate.dir.lastPathComponent).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.muted).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([candidate.dir]) }
                .buttonStyle(.link).pointingHand()
            if busy {
                ProgressView().controlSize(.small).accessibilityLabel("Adding")
            } else {
                Button("Add to Library") { library.recover(candidate) }
                    .disabled(library.recovering != nil || library.readOnly)
                    .help(library.readOnly ? "Quilla is read-only right now" : "Write this recording’s missing details so it appears in the list")
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }

    /// What survives in the folder, in words.
    static func detail(_ candidate: MeetingRecovery.Candidate) -> String {
        let tracks = candidate.audio.count > 1 ? "Microphone and system audio"
            : candidate.audio.first == "mic.caf" ? "Microphone only" : "System audio only"
        let words = candidate.liveWords == 0 ? "no transcript yet"
            : candidate.liveWords == 1 ? "1 word of live transcript saved"
            : "\(candidate.liveWords.formatted()) words of live transcript saved"
        return "\(tracks) · \(words)"
    }
}
