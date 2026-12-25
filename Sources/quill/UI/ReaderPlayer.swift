import AVFoundation
import SwiftUI

extension AVAudioPlayer: AudioVoice {}

enum MeetingAudio {
    /// Measure the tracks meta.json names. Reads headers only and never writes.
    static func timeline(in dir: URL) async -> AudioTimeline {
        guard let meta = try? SessionMeta.read(from: dir) else { return AudioTimeline() }
        return AudioTimeline(tracks: meta.tracks.map { (file: $0.file, speaker: $0.speaker, offsetMs: $0.offsetMs) }) { file in
            guard let url = track(file, in: dir), let audio = try? AVAudioFile(forReading: url) else { return nil }
            let rate = audio.fileFormat.sampleRate
            return rate > 0 ? Double(audio.length) / rate : nil
        }
    }

    /// A track is a regular file directly inside the meeting folder.
    static func track(_ file: String, in dir: URL) -> URL? {
        guard !file.isEmpty, !file.hasPrefix("."), !file.contains("/") else { return nil }
        let url = dir.appendingPathComponent(file)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        return url
    }

    @MainActor static func voice(_ url: URL) -> (any AudioVoice)? {
        guard track(url.lastPathComponent, in: url.deletingLastPathComponent()) != nil,
              let player = try? AVAudioPlayer(contentsOf: url) else { return nil }
        player.enableRate = true
        return player
    }
}

extension MeetingPlayer {
    /// A player for recorded meeting folders.
    static func forRecordings() -> MeetingPlayer {
        MeetingPlayer(measure: { await MeetingAudio.timeline(in: $0) }, open: MeetingAudio.voice)
    }

    static func speedName(_ speed: Float) -> String {
        "\(speed.formatted(.number.precision(.fractionLength(0...2))))×"
    }
}

/// The Playback menu. Its shortcuts carry modifiers so they never take a key
/// from a focused control; plain Space and arrows belong to the player bar.
@MainActor
final class PlaybackCommands: NSObject, NSMenuItemValidation {
    static let shared = PlaybackCommands()
    private(set) weak var player: MeetingPlayer?
    let menu = NSMenu(title: "Playback")

    override init() {
        super.init()
        func arrow(_ key: Int) -> String { UnicodeScalar(UInt16(key)).map { String(Character($0)) } ?? "" }
        for (title, action, key) in [("Play or Pause", #selector(toggle), "p"),
                                     ("Back 10 Seconds", #selector(back), arrow(NSLeftArrowFunctionKey)),
                                     ("Forward 10 Seconds", #selector(forward), arrow(NSRightArrowFunctionKey))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.command, .option]
            item.target = self
        }
        menu.addItem(.separator())
        let speeds = NSMenu(title: "Speed")
        for speed in MeetingPlayer.speeds {
            let item = speeds.addItem(withTitle: MeetingPlayer.speedName(speed), action: #selector(setSpeed(_:)), keyEquivalent: "")
            item.representedObject = speed
            item.target = self
        }
        menu.addItem(withTitle: "Speed", action: nil, keyEquivalent: "").submenu = speeds
    }

    /// Point the menu at the player on screen and add it before Window, once.
    func install(for player: MeetingPlayer, in bar: NSMenu? = NSApp.mainMenu) {
        self.player = player
        guard let bar, !bar.items.contains(where: { $0.submenu === menu }) else { return }
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        let window = bar.items.firstIndex { $0.submenu?.title == "Window" }
        bar.insertItem(item, at: window ?? bar.numberOfItems)
    }

    @objc private func toggle() { player?.toggle() }
    @objc private func back() { player?.skip(-10) }
    @objc private func forward() { player?.skip(10) }
    @objc private func setSpeed(_ item: NSMenuItem) {
        if let speed = item.representedObject as? Float { player?.speed = speed }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let player else { return false }
        if item.action == #selector(setSpeed(_:)) {
            item.state = item.representedObject as? Float == player.speed ? .on : .off
        } else if item.action == #selector(toggle) {
            item.title = player.playing ? "Pause" : "Play"
        }
        return player.available && !player.held && NSApp.modalWindow == nil
            && NSApp.keyWindow?.contentView is NSHostingView<LibraryView>
    }
}

struct PlayerBar: View {
    private func key(_ action: () -> Void) -> KeyPress.Result {
        guard !player.held else { return .ignored }
        action()
        return .handled
    }

    @Bindable var player: MeetingPlayer
    @State private var scrub: Double?
    @State private var dragging = false
    @FocusState private var listening: Bool

    var body: some View {
        let length = player.timeline.duration
        let time = scrub ?? player.position
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 13) {
                HStack(spacing: 9) {
                    Button { player.skip(-10) } label: { Image(systemName: "gobackward.10") }
                        .help("Back 10 seconds (←, or ⌥⌘← anywhere)").accessibilityLabel("Back 10 seconds")
                    Button { player.toggle() } label: {
                        Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 30)).foregroundStyle(Color.rust)
                    }
                    .help(player.held ? "Playback waits while Quilla is recording"
                          : player.playing ? "Pause (Space, or ⌥⌘P anywhere)" : "Play (Space, or ⌥⌘P anywhere)")
                    .accessibilityLabel(player.playing ? "Pause" : "Play")
                    Button { player.skip(10) } label: { Image(systemName: "goforward.10") }
                        .help("Forward 10 seconds (→, or ⌥⌘→ anywhere)").accessibilityLabel("Forward 10 seconds")
                }
                .font(.system(size: 17)).pointingHand().disabled(player.held)
                Text(Transcript.clock(Int(time * 1000)))
                Slider(value: Binding(get: { time }, set: { value in
                    if dragging { scrub = value } else { player.seek(to: value) }
                }), in: 0...max(length, 1)) { editing in
                    dragging = editing
                    if !editing, let target = scrub {
                        player.seek(to: target)
                        scrub = nil
                    }
                }
                .controlSize(.small)
                .accessibilityLabel("Position in recording")
                .accessibilityValue("\(Transcript.clock(Int(time * 1000))) of \(Transcript.clock(Int(length * 1000)))")
                Text(Transcript.clock(Int(length * 1000)))
                Menu {
                    Picker("Playback speed", selection: $player.speed) {
                        ForEach(MeetingPlayer.speeds, id: \.self) { Text(MeetingPlayer.speedName($0)).tag($0) }
                    }.pickerStyle(.inline).labelsHidden()
                } label: {
                    Text(MeetingPlayer.speedName(player.speed)).fontWeight(.medium)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().pointingHand()
                .help("Playback speed").accessibilityLabel("Playback speed")
                if player.failed || !player.timeline.missing.isEmpty {
                    let note = player.failed ? "This Mac couldn’t start playing the recording."
                        : "Part of this meeting’s audio is missing, so playback skips it."
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.rust)
                        .help(note).accessibilityLabel(note)
                }
            }
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.muted)
            .buttonStyle(.plain).frame(height: 50)
        }
        // The bar takes keyboard focus when the user chooses where to listen. Space and
        // the arrows then belong to playback until focus moves to another control.
        .focusable().focused($listening).focusEffectDisabled()
        .onKeyPress(.space) { key { player.toggle() } }
        .onKeyPress(.leftArrow) { key { player.skip(-10) } }
        .onKeyPress(.rightArrow) { key { player.skip(10) } }
        .onChange(of: player.jumps, initial: true) {
            if player.takeKeyboardRequest() { listening = true }
        }
        .onAppear { PlaybackCommands.shared.install(for: player) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if (note.object as? NSWindow)?.contentView is NSHostingView<LibraryView> { player.pause() }
        }
    }
}
