import SwiftUI

@main
struct QuillaApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if let scene = ProcessInfo.processInfo.environment["QUILLA_RENDER"] {
                RenderScene(scene: scene).tint(.pine)
            } else {
                HomeView().tint(.pine)
            }
            #else
            HomeView().tint(.pine)
            #endif
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
@MainActor
private struct RenderScene: View {
    let scene: String

    var body: some View {
        let meeting = Meeting(title: "Design review", durationMs: 754000, transcript: """
        [00:11:23] What should we show in the first prototype?
        [00:11:39] Let’s start with a map of the gardens and a short walking route.
        [00:12:04] We can try it on the west trail this Friday.
        [00:12:30] I’ll bring a printed copy
        """, interim: "I’ll bring a printed copy")
        let recorder = Recorder(meeting: meeting, store: DraftStore(directory: .temporaryDirectory), mic: DeviceMic())
        ZStack {
            Color.paper.ignoresSafeArea()
            if scene == "denied" {
                let _ = recorder.previewDeniedPermission()
                MeetingView(recorder: recorder, hasKey: true, library: nil, settings: {}, close: { _ in })
            } else {
                let _ = recorder.previewCapture(offline: scene == "offline")
                LiveCapture(recorder: recorder, cancel: {})
            }
        }
        .allowsHitTesting(false)
    }
}
#endif

extension Color {
    static let pine = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.21, green: 0.74, blue: 0.62, alpha: 1)
        : UIColor(red: 0.02, green: 0.38, blue: 0.32, alpha: 1) })
    static let paper = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
}

struct PrimaryAction: View {
    let title: String
    let icon: String
    var tint = Color.pine
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 42)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 18))
        .tint(tint)
    }
}

struct Warning: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline)
            .foregroundStyle(.primary)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
    }
}

@MainActor
struct HomeView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var connection: Connection?
    @State private var hasKey = false
    @State private var drafts = [Meeting]()
    @State private var current: Recorder?
    @State private var showSettings = false
    @State private var message: String?
    @State private var problem: String?
    private let store = DraftStore(directory: URL.applicationSupportDirectory.appending(path: "Drafts"))

    var body: some View {
        ZStack {
            Color.paper.ignoresSafeArea()
            if let current {
                MeetingView(recorder: current, hasKey: hasKey, library: connection.map { Library(connection: $0) },
                            settings: { showSettings = true }, close: close)
            } else {
                home
            }
            if scenePhase != .active {
                Color.paper.ignoresSafeArea()
                Image(systemName: "waveform").font(.largeTitle).foregroundStyle(Color.pine)
            }
        }
        .task {
            do {
                connection = try Keychain.connection()
                hasKey = try Keychain.transcriptionKey() != nil
            }
            catch { problem = "Couldn’t open Keychain. Check Settings." }
            reload()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, let current, current.phase == .live || current.phase == .finishing {
                current.checkpoint()
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView(connection: $connection, hasKey: $hasKey) }
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Image(systemName: "waveform").foregroundStyle(Color.pine)
                    Text("Quilla").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                        .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
                }
                if let problem { Warning(text: problem) }
                if let message {
                    Label(message, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.pine)
                }
                VStack(alignment: .leading, spacing: 18) {
                    Text(Date.now, format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.pine)
                    Text(hasKey ? "Ready for\nyour meeting?" : "Set up live\ntranscription")
                        .font(.system(.largeTitle, design: .serif).weight(.medium))
                    if hasKey {
                        Text("Ask everyone first. Audio streams to xAI, even when locked. Up to 30 seconds stay in memory for reconnects. No audio files are saved.")
                            .foregroundStyle(.secondary)
                        PrimaryAction(title: "Record meeting", icon: "mic.fill") {
                            let title = "Meeting · " + Date.now.formatted(date: .abbreviated, time: .shortened)
                            let recorder = Recorder(meeting: Meeting(title: title), store: store, mic: DeviceMic())
                            current = recorder
                            recorder.begin()
                        }
                    } else {
                        Text("Add your own xAI API key to transcribe meetings. Text drafts stay on this iPhone until you save them to your library.")
                            .foregroundStyle(.secondary)
                        PrimaryAction(title: "Set up Quilla", icon: "link") { showSettings = true }
                    }
                }
                .padding(22)
                .background(Color.card, in: RoundedRectangle(cornerRadius: 26))
                if !drafts.isEmpty {
                    Text("On this iPhone").font(.title3.bold())
                    ForEach(drafts) { draft in
                        Button {
                            current = Recorder(meeting: draft, store: store, mic: DeviceMic())
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(draft.title).font(.headline).foregroundStyle(.primary)
                                    Text("\(draft.duration)  ·  \(draft.syncPending == true ? "Sync pending" : draft.interrupted ? "Interrupted" : "Not synced")")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            .multilineTextAlignment(.leading)
                            .padding()
                            .background(Color.card, in: RoundedRectangle(cornerRadius: 18))
                        }.buttonStyle(.plain)
                    }
                }
            }.padding(20)
        }
    }

    private func close(_ result: MeetingView.Result) {
        guard let current else { return }
        message = nil
        problem = nil
        if result == .keep {
            if current.meeting.durationMs > 0 || current.meeting.hasText || current.meeting.interrupted {
                current.checkpoint()
                if current.storageError { return }
            }
        } else {
            do { try store.remove(current.meeting.id) }
            catch { problem = "Couldn’t remove the local copy." }
            if result == .saved { message = "Saved to your library" }
        }
        self.current = nil
        reload()
    }

    private func reload() {
        do {
            drafts = try store.load {
                problem = "A local draft couldn’t be read. Its file hasn’t been removed."
            }
        }
        catch { problem = "Couldn’t read local drafts. Your files haven’t been removed." }
    }
}

extension Recorder {
    func begin() {
        onInterruption = { RecordingAlerts.interrupted() }
        let key = try? Keychain.transcriptionKey()
        start {
            guard let key else { throw TranscriptionError.configuration }
            return XAIStream(key: key)
        }
    }
}
