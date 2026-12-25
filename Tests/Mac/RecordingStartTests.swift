import Foundation
import Testing
@testable import quill

@Test func startDisclosureNamesWhereAudioAndTextGo() {
    #expect(RecordingDisclosure.text(transcription: false, engine: "xai", summary: true, provider: "anthropic")
        == "Transcription is off.")
    #expect(RecordingDisclosure.text(transcription: true, engine: "parakeet", summary: false, provider: "xai")
        == "Audio is transcribed on this Mac.")
    #expect(RecordingDisclosure.text(transcription: true, engine: "xai", summary: true, provider: "anthropic")
        == "Audio goes to xAI for transcription. Anthropic receives the transcript and any meeting notes for a summary.")
    #expect(RecordingDisclosure.text(transcription: true, engine: "parakeet", summary: true, provider: "xai")
        == "Audio is transcribed on this Mac. xAI receives the transcript and any meeting notes for a summary.")
}

#if canImport(AppKit)
@MainActor @Test func startPanelRemovesTheSameDeviceListener() {
    let start = RecordingStart()
    for _ in 0..<2 {
        start.observeDevices(true)
        #expect(start.observingDevices)
        start.observeDevices(false)
        #expect(!start.observingDevices)
    }
}

@MainActor @Test func lastMicrophoneChoiceWinsAcrossTheMenuAndPanel() {
    let options = RecordingPrompt.Options()
    options.selectedFromMenu("built-in")
    options.mic = "headset"
    options.updatedInputs = []
    #expect(options.mic == "headset")
    options.selectedFromMenu(nil)
    #expect(options.mic == nil && options.openedWithMic == nil)
    options.updatedInputs = [.init(id: 2, uid: "headset", name: "Headset")]
    #expect(options.mic == nil)
    options.mic = "headset"
    #expect(options.mic != options.openedWithMic)
}
#endif

@MainActor @Test func recordingHooksDoNothingUntilInstalled() {
    #expect(RecordingHooks.templates().isEmpty && RecordingHooks.defaultTemplate() == nil)
    RecordingHooks.offerStart()
    RecordingHooks.confirmed()
    RecordingHooks.started(URL(fileURLWithPath: "/nonexistent"), false)
    RecordingHooks.templateChosen(URL(fileURLWithPath: "/nonexistent"), "general")
}
