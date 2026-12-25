import Foundation

/// A summary template offered when a recording starts.
struct TemplateChoice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
}

/// What other parts of the app contribute to the start of a recording. Each
/// is one closure with a default that does nothing, so recording never waits
/// on, or fails because of, an optional feature.
@MainActor
enum RecordingHooks {
    /// Templates to choose from at the start; none hides the picker.
    static var templates: () -> [TemplateChoice] = { [] }
    /// The template selected when the panel opens; nil selects "Default".
    static var defaultTemplate: () -> String? = { nil }
    /// A template other than the default was picked for the meeting whose
    /// folder was just created.
    static var templateChosen: (URL, String) -> Void = { _, _ in }
    /// The user pressed Start in the panel; it is still on screen.
    static var confirmed: () -> Void = {}
    /// Show the start panel when nothing is recording or starting; otherwise
    /// do nothing. Never stops a recording. Set by the app controller.
    static var offerStart: () -> Void = {}
    /// A new recording (never a resumed one) is now capturing into this
    /// folder. The flag is true when the user confirmed it in the start
    /// panel and false when it started at once without the panel.
    static var started: (URL, Bool) -> Void = { _, _ in }
}

enum RecordingDisclosure {
    /// One or two sentences on where this recording's audio and text will go.
    static func text(transcription: Bool, engine: String, summary: Bool, provider: String) -> String {
        guard transcription else { return "Transcription is off." }
        var text = engine == "xai" ? "Audio goes to xAI for transcription." : "Audio is transcribed on this Mac."
        if summary {
            text += " \(provider == "xai" ? "xAI" : provider.capitalized) receives the transcript and any meeting notes for a summary."
        }
        return text
    }
}
