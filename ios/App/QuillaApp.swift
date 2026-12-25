import SwiftUI

@main
struct QuillaApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if let scene = ProcessInfo.processInfo.environment["QUILLA_RENDER"] {
                RenderScene(scene: scene).tint(.rust)
            } else {
                HomeView().tint(.rust)
            }
            #else
            HomeView().tint(.rust)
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
        """, summary: scene == "summary" ? "## Route\nTest the west trail on Friday.\n## Next steps\n- Bring a printed map" : nil,
                              interim: "I’ll bring a printed copy")
        let recorder = Recorder(meeting: meeting, store: DraftStore(directory: .temporaryDirectory), mic: DeviceMic())
        ZStack {
            Color.paper.ignoresSafeArea()
            if scene == "library" || scene == "reader" {
                LibraryPreview(detail: scene == "reader")
            } else if scene == "drafts" || scene == "shortcut" {
                HomeView()
            } else if scene == "review" || scene == "summary" {
                MeetingView(recorder: recorder, hasKey: true, library: nil, settings: {}, close: { _ in })
            } else if scene == "denied" {
                let _ = recorder.previewDeniedPermission()
                MeetingView(recorder: recorder, hasKey: true, library: nil, settings: {}, close: { _ in })
            } else {
                let _ = recorder.previewCapture(offline: scene == "offline")
                LiveCapture(recorder: recorder, cancel: {})
            }
        }
        .allowsHitTesting(scene == "library" || scene == "shortcut")
    }
}
#endif

extension Color {
    private static func ink(_ light: Int, _ dark: Int) -> Color {
        Color(UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
    static let rust = ink(0xA14324, 0xF69E78)
    static let clay = ink(0xA14324, 0xAD4626)
    static let paper = ink(0xF6F4EF, 0x1A1918)
    static let card = ink(0xFFFEFB, 0x252423)
}

struct PrimaryAction: View {
    let title: String
    let icon: String
    var tint = Color.clay
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(.white)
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
    @State private var drafts = DraftIndex()
    @State private var draftQuery = ""
    @State private var loading = true
    @State private var opening: UUID?
    @State private var current: Recorder?
    @State private var showSettings = false
    @State private var showLibrary = false
    @State private var credentialsLoaded = false
    @State private var confirmRecording = false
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
                Image("QuillaMark").resizable().frame(width: 48, height: 48).foregroundStyle(Color.rust)
            }
        }
        .task {
            defer {
                credentialsLoaded = true
                handleRecordingRequest()
            }
            #if DEBUG && targetEnvironment(simulator)
            if let scene = ProcessInfo.processInfo.environment["QUILLA_RENDER"] {
                hasKey = true
                if scene == "shortcut" { RecordingRequest.shared.request() }
                return
            }
            #endif
            do {
                connection = try Keychain.connection()
                hasKey = try Keychain.transcriptionKey() != nil
            }
            catch { problem = "Couldn’t open Keychain. Check Settings." }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { handleRecordingRequest() }
            if phase == .background { confirmRecording = false }
            if phase != .active, let current, current.phase == .live || current.phase == .finishing {
                current.checkpoint()
            }
        }
        .onChange(of: RecordingRequest.shared.issuedAt) { _, _ in handleRecordingRequest() }
        .alert("Record this meeting?", isPresented: $confirmRecording) {
            Button("Start recording") { startRecording() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Ask everyone first. Room audio streams to xAI, even when locked. Wait for Recording before locking your iPhone.")
        }
        .sheet(isPresented: $showSettings) { SettingsView(connection: $connection, hasKey: $hasKey) }
        .sheet(isPresented: $showLibrary) {
            if let connection { LibraryView(library: Library(connection: connection)) }
        }
    }

    private var busy: Bool { current != nil || opening != nil || showSettings || showLibrary }

    private func handleRecordingRequest() {
        switch RecordingRequest.shared.take(active: scenePhase == .active, ready: credentialsLoaded,
                                           busy: busy, hasKey: hasKey) {
        case .confirm: confirmRecording = true
        case .setup: showSettings = true
        case nil: break
        }
    }

    private func startRecording() {
        guard current == nil, hasKey, scenePhase == .active else { return }
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["QUILLA_RENDER"] != nil { return }
        #endif
        opening = nil
        let title = "Meeting · " + Date.now.meetingLabel
        let recorder = Recorder(meeting: Meeting(title: title), store: store, mic: DeviceMic())
        current = recorder
        recorder.begin()
    }

    private var home: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                HStack {
                    Image("QuillaMark").resizable().frame(width: 28, height: 28)
                        .foregroundStyle(Color.rust).accessibilityHidden(true)
                    Text("Quilla").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                        .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
                }
                if let problem { Warning(text: problem) }
                if let message {
                    Label(message, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.rust)
                }
                VStack(alignment: .leading, spacing: 18) {
                    Text(Date.now, format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.rust)
                    Text(hasKey ? "Record a meeting" : "Set up live transcription")
                        .font(.system(.largeTitle, design: .serif).weight(.medium))
                    if hasKey {
                        Text("Ask everyone first. Wait for Recording before locking. Audio streams to xAI. Only 30 seconds stay in memory for reconnects. No audio files are saved.")
                            .foregroundStyle(.secondary)
                        PrimaryAction(title: "Record meeting", icon: "mic.fill", action: startRecording)
                    } else {
                        Text("Add your own xAI API key to transcribe meetings. Text drafts stay on this iPhone until you save them to your library.")
                            .foregroundStyle(.secondary)
                        PrimaryAction(title: "Set up Quilla", icon: "link") { showSettings = true }
                    }
                }
                .padding(22)
                .background(Color.card, in: RoundedRectangle(cornerRadius: 26))
                if connection != nil {
                    Button { showLibrary = true } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "books.vertical.fill").font(.title2).foregroundStyle(Color.rust)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Browse library").font(.headline)
                                Text("Search saved meetings from Mac and iPhone")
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
                if !drafts.rows.isEmpty || !draftQuery.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("On this iPhone").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Search local drafts", text: $draftQuery)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                            if !draftQuery.isEmpty {
                                Button("Clear search", systemImage: "xmark.circle.fill") { draftQuery = "" }
                                    .labelStyle(.iconOnly).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal).frame(minHeight: 48)
                        .background(Color.card, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
                if drafts.unreadable { Warning(text: "A local draft couldn’t be read. Its file hasn’t been removed.") }
                if loading {
                    ProgressView("Checking drafts…")
                } else if drafts.rows.isEmpty && !draftQuery.isEmpty {
                    Text("No matching drafts on this iPhone.").foregroundStyle(.secondary)
                }
                ForEach(drafts.rows) { draft in
                    Button { opening = draft.id } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(draft.title.isEmpty ? "Untitled meeting" : draft.title)
                                    .font(.headline).foregroundStyle(.primary)
                                Text(draft.startedAt.meetingLabel)
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Text("\(Meeting.clock(draft.durationMs))  ·  \(draft.syncPending == true ? "Sync pending" : draft.interrupted ? "Interrupted" : "Not synced")")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if opening == draft.id {
                                ProgressView()
                            } else {
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .padding()
                        .background(Color.card, in: RoundedRectangle(cornerRadius: 18))
                    }.buttonStyle(.plain)
                }
            }.padding(20)
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: draftQuery) {
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["QUILLA_RENDER"] != nil {
                drafts = DraftIndex(rows: [
                    DraftRow(Meeting(title: "Garden walk", durationMs: 754000, interrupted: true)),
                    DraftRow(Meeting(title: "Station signs", durationMs: 321000, syncPending: true))
                ])
                return
            }
            #endif
            do {
                if !draftQuery.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
                let result = try await store.index(query: draftQuery)
                if !Task.isCancelled { drafts = result }
            } catch {
                if !Task.isCancelled { problem = "Couldn’t read local drafts. Your files haven’t been removed." }
            }
        }
        .task(id: opening) {
            guard let opening else { return }
            defer { if self.opening == opening { self.opening = nil } }
            do {
                let meeting = try await store.open(opening)
                guard !Task.isCancelled, current == nil, self.opening == opening else { return }
                current = Recorder(meeting: meeting, store: store, mic: DeviceMic())
            } catch {
                if !Task.isCancelled { problem = "Couldn’t open this draft. Its file hasn’t been removed." }
            }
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
        drafts = DraftIndex()
        draftQuery = ""
        self.current = nil
    }
}

extension Recorder {
    func begin() {
        onAlert = { RecordingAlerts.post($0) }
        let key = try? Keychain.transcriptionKey()
        start {
            guard let key else { throw TranscriptionError.configuration }
            return XAIStream(key: key)
        }
    }
}
