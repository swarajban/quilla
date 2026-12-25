import SwiftUI

/// The turns of one transcript. With a player, each turn's heading plays the
/// recording from that moment and the turn being heard stays in view.
struct TranscriptTurns: View {
    let segments: [Transcript.Segment]
    let term: String
    let following: Bool
    var player: MeetingPlayer?
    @State private var tracking = true
    @State private var heard = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let query = term.trimmingCharacters(in: .whitespaces)
        let results = query.isEmpty ? Array(segments.indices) : segments.indices.filter { segments[$0].matches(query) }
        if results.isEmpty {
            Text("No matching turns").foregroundStyle(Color.muted).padding(.top)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(results, id: \.self) { index in
                            Turn(index: index, segment: segments[index], query: query, player: player)
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }.padding(.horizontal, 12)
                }
                .padding(.horizontal, -12)
                .id(query)
                .onScrollPhaseChange { _, phase in
                    if phase == .tracking || phase == .interacting || phase == .decelerating { tracking = false }
                }
                .onChange(of: following && query.isEmpty ? segments.last : nil, initial: true) {
                    if following && query.isEmpty { proxy.scrollTo("latest", anchor: .bottom) }
                }
                .onChange(of: player?.jumps) {
                    tracking = true
                    if let turn = player?.turn, results.contains(turn) { proxy.scrollTo(turn) }
                }
                .onChange(of: player?.turn) { _, turn in
                    let jumped = player?.jumps != heard
                    heard = player?.jumps ?? 0
                    guard tracking || jumped, let turn, results.contains(turn) else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                        proxy.scrollTo(turn, anchor: jumped ? nil : .center)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let player, player.playing, !tracking, let turn = player.turn, results.contains(turn) {
                        Button("Back to what’s playing", systemImage: "speaker.wave.2.fill") {
                            tracking = true
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                proxy.scrollTo(turn, anchor: .center)
                            }
                        }
                        .buttonStyle(.plain).pointingHand()
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 13).frame(height: 28)
                        .background(Color.clay, in: Capsule())
                        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
    }
}

private struct Turn: View {
    let index: Int
    let segment: Transcript.Segment
    let query: String
    let player: MeetingPlayer?
    @State private var hovered = false

    var body: some View {
        let current = player?.turn == index
        VStack(alignment: .leading, spacing: 6) {
            if let player {
                let clock = Transcript.clock(segment.start_ms)
                Button { player.play(from: Double(segment.start_ms) / 1000) } label: {
                    HStack(spacing: 10) {
                        heading
                        Image(systemName: current && player.playing ? "speaker.wave.2.fill" : "play.fill")
                            .font(.system(size: 10)).foregroundStyle(Color.rust)
                            .opacity(hovered || current ? 1 : 0)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).pointingHand().onHover { hovered = $0 }
                .help("Play from \(clock)")
                .accessibilityLabel("\(segment.displayName), \(clock)").accessibilityHint("Plays the recording from here")
            } else {
                HStack(spacing: 10) { heading }.textSelection(.enabled)
            }
            highlighted(segment.text).font(.system(size: 16)).lineSpacing(5).textSelection(.enabled)
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.rust.opacity(current ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, -12)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    @ViewBuilder private var heading: some View {
        highlighted(segment.displayName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(segment.speaker == "me" ? Color.rust : Color.sage)
        Text(Transcript.clock(segment.start_ms))
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.muted)
    }

    private func highlighted(_ line: String) -> Text {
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
