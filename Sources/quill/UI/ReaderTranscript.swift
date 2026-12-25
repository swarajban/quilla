import SwiftUI

/// One transcript: a find bar that steps through matches, and the turns. With
/// audio, a turn's heading plays the recording from that moment and the turn
/// being heard stays in view.
struct TranscriptTurns: View {
    @Bindable var library: MeetingLibrary
    let segments: [Transcript.Segment]
    let following: Bool
    /// The recording can be played, so headings are buttons.
    let audible: Bool
    @State private var tracking = true
    @State private var heard = 0
    @State private var cursor = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var player: MeetingPlayer { library.player }

    var body: some View {
        let query = library.find.trimmingCharacters(in: .whitespaces)
        let matches = TranscriptFind.matches(query, in: segments)
        let found = matches.isEmpty ? nil : matches[min(cursor, matches.count - 1)]
        let voices = TranscriptFind.voices(in: segments)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                SearchBox(prompt: "Find words or a speaker", text: $library.find, shortcut: "⌘F", focus: $library.focusFind) {
                    step(1, in: matches)
                }
                .onChange(of: library.find) { if !library.find.isEmpty { library.showTranscript = true } }
                if !query.isEmpty {
                    Text(matches.isEmpty ? "No matches" : "\(min(cursor, matches.count - 1) + 1) of \(matches.count)")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.muted).fixedSize()
                    HStack(spacing: 2) {
                        Button { step(-1, in: matches) } label: { Image(systemName: "chevron.up").frame(width: 24, height: 24) }
                            .keyboardShortcut("g", modifiers: [.command, .shift])
                            .help("Previous match (⇧⌘G)").accessibilityLabel("Previous match")
                        Button { step(1, in: matches) } label: { Image(systemName: "chevron.down").frame(width: 24, height: 24) }
                            .keyboardShortcut("g", modifiers: .command)
                            .help("Next match (⌘G or Return)").accessibilityLabel("Next match")
                    }
                    .buttonStyle(.plain).pointingHand().foregroundStyle(Color.muted).disabled(matches.count < 2)
                }
            }
            .padding(.vertical, 16)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(segments.indices, id: \.self) { index in
                            Turn(index: index, segment: segments[index], query: query, player: player, audible: audible,
                                 tint: SpeakerTint.color(voices[segments[index].speaker]),
                                 continues: index > 0 && segments[index - 1].speaker == segments[index].speaker,
                                 found: found == index)
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }.padding(.horizontal, 12)
                }
                .padding(.horizontal, -12)
                .onScrollPhaseChange { _, phase in
                    if phase == .tracking || phase == .interacting || phase == .decelerating { tracking = false }
                }
                .onChange(of: following && query.isEmpty ? segments.last : nil, initial: true) {
                    if following && query.isEmpty { proxy.scrollTo("latest", anchor: .bottom) }
                }
                .onChange(of: query, initial: true) {
                    let landing = library.landing?.kind == .transcript ? library.landing?.segment : nil
                    cursor = landing.flatMap { turn in matches.firstIndex { $0 >= turn } } ?? 0
                    if matches.isEmpty, let landing, segments.indices.contains(landing) { proxy.scrollTo(landing, anchor: .center) }
                }
                .onChange(of: found, initial: true) {
                    if let found { move(proxy, to: found, anchor: .center) }
                }
                .onChange(of: player.reveals, initial: true) {
                    if let turn = player.spotlight, segments.indices.contains(turn) { move(proxy, to: turn, anchor: .center) }
                }
                .onChange(of: player.jumps) {
                    tracking = true
                    if let turn = player.turn, segments.indices.contains(turn) { proxy.scrollTo(turn) }
                }
                .onChange(of: player.turn) { _, turn in
                    let jumped = player.jumps != heard
                    heard = player.jumps
                    guard audible, tracking || jumped, let turn, segments.indices.contains(turn) else { return }
                    move(proxy, to: turn, anchor: jumped ? nil : .center)
                }
                .overlay(alignment: .bottom) {
                    if audible, player.playing, !tracking, let turn = player.turn, segments.indices.contains(turn) {
                        Button("Back to what’s playing", systemImage: "speaker.wave.2.fill") {
                            tracking = true
                            move(proxy, to: turn, anchor: .center)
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

    private func step(_ direction: Int, in matches: [Int]) {
        guard !matches.isEmpty else { return }
        cursor = (min(cursor, matches.count - 1) + direction + matches.count) % matches.count
    }

    private func move(_ proxy: ScrollViewProxy, to turn: Int, anchor: UnitPoint?) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            proxy.scrollTo(turn, anchor: anchor)
        }
    }
}

/// A steady colour for each voice in a meeting: rust for you, then one per
/// other speaker in the order they first speak.
enum SpeakerTint {
    private static func ink(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    private static let others = [Color.sage, ink(0x4F5B93, 0xAAB6EE), ink(0x7D4A78, 0xD9A9D3),
                                 ink(0x806319, 0xDFC27A), ink(0x2E6C8E, 0x8FC7E3), ink(0x5E6B2F, 0xBFCB8B)]

    /// `voice` is nil for you, else the speaker's place among the others.
    static func color(_ voice: Int?) -> Color {
        voice.map { others[$0 % others.count] } ?? .rust
    }
}

private struct Turn: View {
    let index: Int
    let segment: Transcript.Segment
    let query: String
    let player: MeetingPlayer
    let audible: Bool
    let tint: Color
    /// The same speaker as the turn above, so the name is not repeated.
    let continues: Bool
    /// The find match the reader is on.
    let found: Bool
    @State private var hovered = false

    var body: some View {
        let current = audible ? player.turn == index : player.spotlight == index
        let clock = Transcript.clock(segment.start_ms)
        VStack(alignment: .leading, spacing: 6) {
            if audible {
                Button { player.play(from: Double(segment.start_ms) / 1000) } label: {
                    HStack(spacing: 10) {
                        heading(clock)
                        Image(systemName: current && player.playing ? "speaker.wave.2.fill" : "play.fill")
                            .font(.system(size: 10)).foregroundStyle(Color.rust)
                            .opacity(hovered || current ? 1 : 0)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).pointingHand().onHover { hovered = $0 }
                .help("Play from \(clock)")
                .accessibilityLabel("\(segment.displayName), \(clock)").accessibilityHint("Plays the recording from here")
            } else {
                HStack(spacing: 10) { heading(clock) }.textSelection(.enabled)
            }
            highlighted(segment.text).font(.system(size: 16)).lineSpacing(5).textSelection(.enabled)
        }
        .padding(.top, continues ? 2 : 8).padding(.bottom, 8).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(found ? Color.yellow.opacity(0.13) : Color.rust.opacity(current ? 0.09 : 0),
                    in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, -12)
        .accessibilityElement(children: audible ? .contain : .combine)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    @ViewBuilder private func heading(_ clock: String) -> some View {
        if !continues {
            highlighted(segment.displayName)
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(tint)
        }
        Text(clock).font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.muted)
    }

    private func highlighted(_ line: String) -> Text {
        guard !query.isEmpty else { return Text(line) }
        var text = AttributedString(line)
        var start = text.startIndex
        while let range = text[start...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]),
              range.upperBound > start {
            text[range].backgroundColor = Color.yellow.opacity(found ? 0.6 : 0.35)
            start = range.upperBound
        }
        return Text(text)
    }
}
