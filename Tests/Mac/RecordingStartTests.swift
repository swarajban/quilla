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

@MainActor @Test func recordingHooksDoNothingUntilInstalled() {
    #expect(RecordingHooks.templates().isEmpty && RecordingHooks.defaultTemplate() == nil)
    RecordingHooks.offerStart()
    RecordingHooks.confirmed()
    RecordingHooks.started(URL(fileURLWithPath: "/nonexistent"), false)
    RecordingHooks.templateChosen(URL(fileURLWithPath: "/nonexistent"), "general")
}
