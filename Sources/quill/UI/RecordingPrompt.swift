import CoreAudio
import SwiftUI

/// Confirms a new recording: its name, microphone and where the audio goes.
/// It is an ordinary panel, not a modal session, so the rest of the app keeps
/// running while it is open and nothing can wait on it forever. Return starts,
/// Escape cancels, and asking for it again brings the same panel forward.
@MainActor
final class RecordingStart {
    static let identifier = NSUserInterfaceItemIdentifier("quilla.record")
    private static let meetKey = "recordingSeparatesMeetSpeakers"

    /// Escape always dismisses, whatever has focus inside the panel.
    private final class Panel: NSPanel {
        var cancel: () -> Void = {}
        var opened = Date()

        override func cancelOperation(_ sender: Any?) {
            cancel()
        }

        /// A menu that asked for the panel can hand the keyboard back to the
        /// window that had it as it closes. Losing it in the first moments is
        /// that, not the user choosing another window, so take it again:
        /// the name field must be typed into and Return must start.
        override func resignKey() {
            super.resignKey()
            guard isVisible, Date().timeIntervalSince(opened) < 0.5 else { return }
            RunLoop.main.perform { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isVisible, !self.isKeyWindow, NSApp.modalWindow == nil else { return }
                    self.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    /// A click on Start or Cancel acts even when the panel is not the key
    /// window at that moment, instead of only bringing it forward.
    private final class Host<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
    private var panel: Panel?
    private var current: RecordingPrompt.Options?
    private var devices = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private lazy var refresh: @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void = { [weak self] _, _ in
        guard let self else { return }
        MainActor.assumeIsolated {
            self.current?.updatedInputs = InputDevices.inputs()
        }
    }

    private(set) var observingDevices = false

    func observeDevices(_ enabled: Bool) {
        guard observingDevices != enabled else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        let result = enabled
            ? AudioObjectAddPropertyListenerBlock(system, &devices, .main, refresh)
            : AudioObjectRemovePropertyListenerBlock(system, &devices, .main, refresh)
        if result == noErr { observingDevices = enabled }
    }

    func selectedFromMenu(_ uid: String?) {
        current?.selectedFromMenu(uid)
    }
    /// Rows another feature shows under the meeting name, such as a calendar
    /// event to attach. It keeps its own state; the panel only displays it
    /// and lends it the name being typed. Called once each time the panel opens.
    static var accessory: ((Binding<String>) -> AnyView)?

    private static var canSeparate: Bool {
        Config.transcriptionEnabled() && Config.transcriptionEngine() == "xai"
    }

    /// The Google Meet choice made the last time a recording was confirmed.
    static var separatesMeetSpeakers: Bool {
        get { canSeparate && UserDefaults.standard.bool(forKey: meetKey) }
        set { if canSeparate { UserDefaults.standard.set(newValue, forKey: meetKey) } }
    }

    func show(in root: URL, start: @escaping (RecordingPrompt.Options) -> Void) {
        if let panel {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let options = RecordingPrompt.Options()
        options.selectedFromMenu(InputDevices.selectedUID)
        current = options
        observeDevices(true)
        options.meet = Self.separatesMeetSpeakers
        options.template = RecordingHooks.defaultTemplate()
        let processing = RecordingDisclosure.text(
            transcription: Config.transcriptionEnabled(), engine: Config.transcriptionEngine(),
            summary: Config.summaryEnabled(), provider: Config.summaryProvider())
        let prompt = RecordingPrompt(
            options: options, names: Array(RecentNames.list(from: root).prefix(20)), inputs: InputDevices.inputs(),
            canSeparate: Self.canSeparate, processing: processing, templates: RecordingHooks.templates(),
            defaultTemplate: options.template,
            accessory: Self.accessory?(Bindable(options).name),
            start: { [weak self] in
                RecordingHooks.confirmed()
                self?.close()
                start(options)
            },
            cancel: { [weak self] in self?.close() })
        let panel = Panel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                          backing: .buffered, defer: false)
        panel.cancel = { [weak self] in self?.close() }
        panel.identifier = Self.identifier
        panel.title = "Record meeting"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let view = Host(rootView: prompt)
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        panel.center()
        self.panel = panel
        panel.opened = Date()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let panel else { return }
        observeDevices(false)
        current = nil
        self.panel = nil
        panel.orderOut(nil)
        // Closing is asked for from inside the panel's own event handling.
        RunLoop.main.perform { withExtendedLifetime(panel) {} }
    }
}

struct RecordingPrompt: View {
    @Observable final class Options {
        var name = ""
        var mic: String?
        var openedWithMic: String?
        var updatedInputs: [InputDevices.Device]?

        func selectedFromMenu(_ uid: String?) {
            mic = uid
            openedWithMic = uid
        }
        var meet = false
        var template: String?
    }

    let options: Options
    let names: [String]
    let inputs: [InputDevices.Device]
    let canSeparate: Bool
    let processing: String
    var templates = [TemplateChoice]()
    var defaultTemplate: String?
    var accessory: AnyView?
    var start: () -> Void = {}
    var cancel: () -> Void = {}
    @FocusState private var naming: Bool

    var body: some View {
        @Bindable var options = options
        let inputs = options.updatedInputs ?? self.inputs
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Plume().frame(width: 26, height: 26)
                Text("Record meeting").font(.system(size: 24, weight: .semibold, design: .serif))
            }
            HStack {
                TextField("Meeting name (optional)", text: $options.name).focused($naming)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                if !names.isEmpty {
                    Menu("Recent") {
                        ForEach(names, id: \.self) { name in Button(name) { options.name = name } }
                    }.fixedSize().pointingHand()
                }
            }
            if let accessory { accessory }
            Picker("Microphone", selection: $options.mic) {
                Text("System default").tag(nil as String?)
                if let mic = options.mic, !inputs.contains(where: { $0.uid == mic }) {
                    Text("Selected mic offline · use default").tag(Optional(mic))
                }
                ForEach(inputs, id: \.uid) { input in Text(input.name).tag(Optional(input.uid)) }
            }.pointingHand()
            if !templates.isEmpty {
                Picker("Summary", selection: $options.template) {
                    if !templates.contains(where: { $0.id == defaultTemplate }) {
                        Text("Default").tag(defaultTemplate)
                    }
                    ForEach(templates) { template in Text(template.name).tag(Optional(template.id)) }
                }.pointingHand()
            }
            if canSeparate {
                Toggle("Google Meet — separate remote speakers", isOn: $options.meet)
                    .toggleStyle(.switch).controlSize(.small).pointingHand()
            }
            Text("Quilla records your microphone and all Mac audio. Make sure everyone agrees before you start. \(processing)")
                .foregroundStyle(Color.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("⌥⌘R skips this step").font(.system(size: 11)).foregroundStyle(Color.muted).lineLimit(1).fixedSize()
                Spacer()
                Button("Cancel", action: cancel).pointingHand().keyboardShortcut(.cancelAction)
                Button("Start recording", action: start)
                    .buttonStyle(.borderedProminent).pointingHand().keyboardShortcut(.defaultAction)
            }.controlSize(.large)
        }
        .padding([.horizontal, .bottom], 26).padding(.top, 8).frame(width: 440).background(Color.paper.ignoresSafeArea())
        .tint(Color.rust).onAppear { naming = true }
    }
}
