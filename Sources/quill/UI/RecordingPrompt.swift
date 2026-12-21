import SwiftUI

struct RecordingPrompt: View {
    @Observable final class Options {
        var name = ""
        var mic: String?
        var meet = false
    }

    let options: Options
    let names: [String]
    let inputs: [InputDevices.Device]
    let canSeparate: Bool
    let processing: String
    @FocusState private var naming: Bool

    static func ask(in root: URL) -> Options? {
        let options = Options()
        let inputs = InputDevices.inputs()
        options.mic = InputDevices.selectedUID
        let transcribe = Config.transcriptionEnabled()
        let cloud = transcribe && Config.transcriptionEngine() == "xai"
        var processing = cloud ? "Audio goes to xAI for transcription."
            : transcribe ? "Audio is transcribed on this Mac." : "Transcription is off."
        if transcribe && Config.summaryEnabled() {
            let provider = Config.summaryProvider() == "xai" ? "xAI" : Config.summaryProvider().capitalized
            processing += " \(provider) receives the transcript for a summary."
        }
        let prompt = Self(options: options, names: Array(RecentNames.list(from: root).prefix(20)),
                          inputs: inputs, canSeparate: cloud, processing: processing)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.titlebarAppearsTransparent = true
        let view = NSHostingView(rootView: prompt)
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        defer { panel.orderOut(nil) }
        return NSApp.runModal(for: panel) == .OK ? options : nil
    }

    var body: some View {
        @Bindable var options = options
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
            Picker("Microphone", selection: $options.mic) {
                Text("System default").tag(nil as String?)
                if let mic = options.mic, !inputs.contains(where: { $0.uid == mic }) {
                    Text("Selected mic offline · use default").tag(Optional(mic))
                }
                ForEach(inputs, id: \.uid) { input in Text(input.name).tag(Optional(input.uid)) }
            }.pointingHand()
            if canSeparate {
                Toggle("Google Meet — separate remote speakers", isOn: $options.meet)
                    .toggleStyle(.switch).controlSize(.small).pointingHand()
            }
            Text("Quilla records your microphone and all Mac audio. Make sure everyone agrees before you start. \(processing)")
                .foregroundStyle(Color.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { NSApp.stopModal(withCode: .cancel) }.pointingHand().keyboardShortcut(.cancelAction)
                Button("Start recording") { NSApp.stopModal(withCode: .OK) }
                    .buttonStyle(.borderedProminent).pointingHand().keyboardShortcut(.defaultAction)
            }.controlSize(.large)
        }
        .padding([.horizontal, .bottom], 26).padding(.top, 8).frame(width: 440).background(Color.paper.ignoresSafeArea())
        .tint(Color.rust).onAppear { naming = true }
    }
}
