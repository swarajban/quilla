import SwiftUI

@MainActor
struct LiveCapture: View {
    let recorder: Recorder
    let cancel: () -> Void
    @State private var following = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height

    private var compact: Bool { height == .compact || typeSize.isAccessibilitySize }
    private var live: Bool { recorder.phase == .live }
    private var connecting: Bool { recorder.phase == .connecting }
    private var atRisk: Bool { recorder.link == .reconnecting || recorder.link == .catchingUp }

    var body: some View {
        VStack(spacing: compact ? 8 : 16) {
            HStack(spacing: 10) {
                if live {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red).accessibilityHidden(true)
                    Text("Recording").font(.headline)
                } else {
                    ProgressView()
                    Text(connecting ? "Connecting…" : "Finishing…").font(.headline)
                }
                Spacer(minLength: 0)
                CaptureClock(recorder: recorder, compact: compact)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            if !compact && live {
                InputMeter(recorder: recorder)
            }
            if compact {
                ScrollView { notices }.frame(maxHeight: noticeText == nil && !recorder.storageError ? 0 : 96)
            } else {
                notices
            }
            VStack(spacing: 0) {
                HStack {
                    Text("Live transcript").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(following ? "Pause scroll" : "Follow live", systemImage: following ? "pause" : "arrow.down") {
                        following.toggle()
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
                    .accessibilityHint("Changes scrolling only. Recording continues.")
                }
                .padding(.horizontal)
                Divider()
                liveText
            }
            .background(Color.card, in: RoundedRectangle(cornerRadius: 22))
            if connecting {
                Button("Cancel") { recorder.stop(); cancel() }.buttonStyle(.bordered)
            } else {
                PrimaryAction(title: live ? "Stop recording" : "Finishing transcript",
                              icon: "stop.fill", tint: Color(red: 0.72, green: 0.16, blue: 0.14)) { recorder.stop() }
                    .disabled(!live)
                    .accessibilityHint(atRisk ? "Unsent audio will be lost." : "Stops the microphone and keeps your text draft.")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, compact ? 4 : 16)
        .onChange(of: recorder.link) { previous, current in
            guard live, previous != current else { return }
            switch current {
            case .reconnecting: announce("Connection lost. Recording continues. Only 30 seconds of audio can replay.")
            case .catchingUp: announce("Reconnected. Catching up.")
            case .streaming where previous == .catchingUp || previous == .reconnecting:
                announce("Transcription is live.")
            default: break
            }
        }
        .onChange(of: recorder.storageError) { _, failed in
            if failed { announce("Draft not saved. Keep this screen open.") }
        }
    }

    private func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private var noticeText: String? {
        guard live else { return nil }
        switch recorder.link {
        case .streaming:
            if recorder.droppedAudio { return "Some audio fell outside the 30-second window. Words may be missing." }
            return recorder.meeting.mayHaveGaps == true ? "Some words may be missing after an interruption." : nil
        case .rotating: return "Renewing transcription. The microphone is still on."
        case .reconnecting:
            let detail = recorder.droppedAudio ? "Older audio was lost." : "Only the last 30 seconds can replay."
            return "Reconnecting · \(recorder.bufferedSeconds)s queued. \(detail) Stopping discards unsent audio."
        case .catchingUp, .buffering:
            return "Catching up · \(recorder.bufferedSeconds)s queued. Wait before stopping to keep those words."
        }
    }

    @ViewBuilder private var notices: some View {
        if recorder.storageError { Warning(text: "Draft not saved. Keep this screen open.") }
        if let noticeText { Warning(text: noticeText) }
    }

    private var liveText: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if recorder.meeting.hasText {
                    Text(recorder.meeting.annotatedTranscript)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineSpacing(6)
                        .textSelection(.enabled)
                        .padding()
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "waveform").font(.title).foregroundStyle(Color.rust)
                        Text(connecting ? "Waiting for a secure connection" : "Speech will appear here")
                            .foregroundStyle(.secondary)
                    }.padding()
                }
                Color.clear.frame(height: 1).id("end")
            }
            .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { value in
                if value.translation.height > 12 { following = false }
            })
            .onChange(of: recorder.meeting.transcript, initial: true) { _, _ in
                if following { proxy.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: following) { _, follow in
                if follow { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }
}

@MainActor
private struct CaptureClock: View {
    let recorder: Recorder
    let compact: Bool

    var body: some View {
        Text(Meeting.clock(recorder.elapsedSeconds * 1000))
            .font(compact ? .headline : .title.weight(.medium))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
            .accessibilityLabel("Elapsed time")
            .accessibilityValue(Meeting.clock(recorder.elapsedSeconds * 1000))
    }
}

@MainActor
private struct InputMeter: View {
    let recorder: Recorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack {
            Label("Microphone", systemImage: "mic.fill")
                .font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            if reduceMotion {
                Text("On").font(.subheadline.weight(.medium))
            } else {
                HStack(spacing: 4) {
                    ForEach(0..<10, id: \.self) { index in
                        Capsule().fill(index < recorder.inputLevel ? Color.rust : .secondary.opacity(0.2))
                            .frame(width: 10, height: 8)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone input")
        .accessibilityValue("\(recorder.inputLevel) out of 10")
    }
}
