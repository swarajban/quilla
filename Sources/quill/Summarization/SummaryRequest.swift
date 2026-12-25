import Foundation

/// Optional facts about the meeting from outside the recording (a calendar
/// title, who was invited). Nothing in the summary seam reads these on its
/// own: a caller that holds the user's consent supplies them.
struct SummaryContext: Sendable, Equatable {
    var title: String?
    var participants: [String] = []

    var isEmpty: Bool {
        (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && participants.isEmpty
    }
}

/// Everything one summary needs. The transcript, the user's notes and the
/// context are text and go only to `destination`, the provider pinned for
/// this recording.
struct SummaryRequest: Sendable {
    var transcript: Transcript
    var destination: SummaryDestination
    var model: String
    var template: SummaryTemplate = .general
    /// The user's own notes as `MeetingNotes.prompt` renders them.
    var notes: String?
    var context: SummaryContext?
    var started: Date?
    /// The user's `summary.prompt` override. It replaces the template's
    /// instructions; the safety clause still rides along.
    var customPrompt: String?
    var timeZone: TimeZone = .current
    /// Receives the summary so far, in its stored form, as it is written.
    var progress: (@Sendable (String) -> Void)?

    /// The request for a meeting folder: the transcript plus what the folder
    /// and the user's settings add to it.
    static func meeting(_ transcript: Transcript, in dir: URL, meta: Data?,
                        destination: SummaryDestination, model: String) -> Self {
        var request = Self(transcript: transcript, destination: destination, model: model)
        request.customPrompt = Config.summaryPrompt()
        request.template = SummaryTemplates.resolve(for: dir)
        request.notes = MeetingNotes.read(in: dir)?.prompt
        request.context = Summarizer.context?(dir)
        if let meta, let json = try? JSONSerialization.jsonObject(with: meta) as? [String: Any],
           let started = json["started"] as? String {
            request.started = ISO8601DateFormatter().date(from: started)
        }
        return request
    }
}
