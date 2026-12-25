import SwiftUI

/// The meeting being recorded: the notepad beside the live transcript.
struct LiveMeetingView: View {
    let library: MeetingLibrary
    let live: MeetingLibrary.Live

    private var status: LiveStatus { LiveStatus(stream: live.stream, quiet: live.quiet) }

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
                        NotesPane(dir: live.meeting.id, focused: true)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        title("Live transcript", symbol: "waveform").padding(.leading, 22)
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
                Label("Mic + system audio", systemImage: "mic")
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
            }
        }
        .font(.system(size: 12)).accessibilityElement(children: .combine)
    }
}

/// Live turns that stay on the newest words until the reader scrolls away,
/// then wait with a way back.
private struct LiveTranscript: View {
    let segments: [Transcript.Segment]
    let status: LiveStatus
    @State private var following = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Position: Equatable {
        let offset: CGFloat
        let remaining: CGFloat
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
                    } else if abs(new.offset - old.offset) > 0.5 {
                        // The reader moved: keep following only near the end.
                        following = new.remaining < 60
                    } else if following {
                        // The transcript grew underneath: stay on the newest words.
                        proxy.scrollTo("latest", anchor: .bottom)
                    }
                }
                .onChange(of: segments, initial: true) {
                    if following { proxy.scrollTo("latest", anchor: .bottom) }
                }
                .overlay(alignment: .bottom) {
                    if !following {
                        Button {
                            following = true
                            proxy.scrollTo("latest", anchor: .bottom)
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
