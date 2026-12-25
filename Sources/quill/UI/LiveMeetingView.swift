import SwiftUI

/// The meeting being recorded: the notepad beside the live transcript.
struct LiveMeetingView: View {
    let library: MeetingLibrary
    let live: MeetingLibrary.Live

    private let signals = LiveSignals.shared
    private var status: LiveStatus {
        LiveStatus(stream: live.stream, quiet: live.quiet, stopsIn: signals.stopsIn, recordOnly: signals.recordOnly)
    }

    var body: some View {
        content.onChange(of: library.focusFind, initial: true) { library.focusFind = false }
    }

    private var content: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.horizontal, 30).padding(.top, geometry.size.height < 620 ? 12 : 24).padding(.bottom, 16)
                Divider()
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        title("Your notes", symbol: "square.and.pencil").padding(.leading, 30)
                        NotesPane(dir: live.meeting.id, focused: true, editable: !library.readOnly)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        title(signals.recordOnly ? "Audio" : "Live transcript", symbol: "waveform").padding(.leading, 22)
                        state.padding(.horizontal, 22).padding(.bottom, 10)
                        LiveTranscript(segments: live.segments, status: status)
                    }
                    .frame(width: max(250, min(400, geometry.size.width * 0.4)))
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("RECORDING").tracking(1.4)
                    Text(live.elapsed).monospacedDigit()
                }
                .accessibilityElement(children: .ignore).accessibilityLabel("Recording, \(live.elapsed) elapsed")
                Spacer()
                Button("Stop", systemImage: "stop.fill") { library.record() }
                    .buttonStyle(.bordered).controlSize(.small).pointingHand().help("Stop recording (⌘R)")
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.rust)
            Text(live.meeting.title)
                .font(.system(size: 30, weight: .semibold, design: .serif))
                .lineLimit(1).minimumScaleFactor(0.7).textSelection(.enabled)
            HStack(spacing: 17) {
                Text("Started \(live.meeting.time)")
                LiveLevels()
                if live.meeting.meet { Label("Google Meet", systemImage: "video") }
            }.font(.system(size: 13)).foregroundStyle(Color.muted).lineLimit(1)
        }
    }

    private func title(_ name: String, symbol: String) -> some View {
        Label(name, systemImage: symbol)
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.rust).frame(height: 40)
    }

    private var state: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle().fill(status.tone == .attention ? Color.rust : status.tone == .steady ? Color.sage : Color.muted)
                .frame(width: 7, height: 7).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(status.text).fontWeight(.medium)
                    .foregroundStyle(status.tone == .attention ? Color.rust : Color.type)
                if let detail = status.detail {
                    Text(detail).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
                }
                if signals.stopsIn != nil {
                    Button("Keep Recording") { signals.keepRecording() }
                        .buttonStyle(.bordered).controlSize(.small).pointingHand().padding(.top, 3)
                        .help("Carry on through the silence; this recording will not stop by itself")
                }
            }
        }
        .font(.system(size: 12))
    }
}

/// A small meter for each recorded track, so it is plain that both the
/// microphone and the Mac's own audio are arriving.
private struct LiveLevels: View {
    private let signals = LiveSignals.shared

    var body: some View {
        HStack(spacing: 14) {
            meter("Mic", symbol: "mic", level: signals.microphone)
            meter("Mac audio", symbol: "speaker.wave.2", level: signals.system)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone \(signals.microphone > 0.05 ? "has sound" : "is quiet"). Mac audio \(signals.system > 0.05 ? "has sound" : "is quiet").")
    }

    private func meter(_ name: String, symbol: String, level: Float) -> some View {
        HStack(spacing: 6) {
            Label(name, systemImage: symbol)
            Capsule().fill(Color.muted.opacity(0.22)).frame(width: 46, height: 5)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.sage)
                        .frame(width: level > 0 ? max(5, 46 * CGFloat(min(1, level))) : 0, height: 5)
                }
        }
    }
}

/// Live turns that stay on the newest words until the reader scrolls away,
/// then wait with a way back.
private struct LiveTranscript: View {
    let segments: [Transcript.Segment]
    let status: LiveStatus
    @State private var following = true
    /// When this view last scrolled to the newest words by itself.
    @State private var pinned = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Position: Equatable {
        let offset: CGFloat
        let remaining: CGFloat
    }

    private func pin(_ proxy: ScrollViewProxy) {
        pinned = Date()
        proxy.scrollTo("latest", anchor: .bottom)
    }

    var body: some View {
        if segments.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "waveform").font(.title2)
                Text(status.tone == .steady && status.detail == nil ? "Waiting for speech" : status.text)
                    .font(.system(size: 17, weight: .medium, design: .serif))
            }
            .foregroundStyle(Color.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(segments.indices, id: \.self) { index in
                            let segment = segments[index]
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(segment.displayName).font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(segment.speaker == "me" ? Color.rust : Color.sage)
                                    Text(Transcript.clock(segment.start_ms))
                                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(Color.muted)
                                }
                                Text(segment.text).font(.system(size: 14)).lineSpacing(4)
                            }
                            .textSelection(.enabled)
                        }
                        Color.clear.frame(height: 2).id("latest")
                    }
                    .padding(.horizontal, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onScrollGeometryChange(for: Position.self) { geometry in
                    Position(offset: geometry.contentOffset.y,
                             remaining: geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height)
                } action: { old, new in
                    if new.remaining < 8 {
                        // At the very end, however it got there.
                        following = true
                    } else if Date().timeIntervalSince(pinned) < 0.3 {
                        // Still settling after our own scroll, which can land a
                        // little short while row heights are estimates. That is
                        // not the reader leaving.
                    } else if abs(new.offset - old.offset) > 0.5 {
                        // The reader moved: keep following only near the end.
                        following = new.remaining < 60
                    } else if following {
                        // The transcript grew underneath: stay on the newest words.
                        pin(proxy)
                    }
                }
                .onChange(of: segments, initial: true) {
                    if following { pin(proxy) }
                }
                .overlay(alignment: .bottom) {
                    if !following {
                        Button {
                            following = true
                            pin(proxy)
                        } label: {
                            Label("Jump to latest", systemImage: "arrow.down")
                                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 12).frame(height: 28)
                                .background(Color.clay, in: Capsule()).contentShape(Capsule())
                        }
                        .buttonStyle(.plain).shadow(color: .black.opacity(0.18), radius: 5, y: 2).pointingHand()
                        .help("Show the newest words and keep following them")
                        .padding(.bottom, 12)
                        .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: following)
            }
        }
    }
}
