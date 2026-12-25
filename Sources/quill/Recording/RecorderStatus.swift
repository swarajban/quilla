import Foundation

/// Everything the menu bar says about the recorder, derived in one place so
/// the icon, its text and the menu can never disagree.
struct RecorderStatus: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        /// Recording is not possible until permissions or folders are fixed.
        case unavailable
        case idle
        /// Start was confirmed; the microphone and system audio are opening.
        case starting
        case recording(seconds: Int)
        /// Stop was pressed; the files are being closed and handed over.
        case finishing
    }

    /// What is happening to a finished meeting, named by its title.
    enum Pipeline: Equatable, Sendable {
        case transcribing(String, queued: Int)
        case writingNotes(String)
        case failed(String)
    }

    var phase = Phase.idle
    var pipeline: Pipeline?
    /// The live transcription state while recording; nil when it is off.
    var stream: String?
    /// Both tracks have been silent for a while.
    var quiet = false
    /// Seconds until silence stops the recording, while that countdown runs.
    var stopsIn: Int?
    /// The user asked to quit once the notes in progress are written.
    var quitsWhenDone = false
    var showsElapsed = true

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    var isProcessing: Bool {
        switch pipeline {
        case .transcribing, .writingNotes: true
        case .failed, nil: false
        }
    }

    /// The text beside the feather. Empty when idle, so the item stays small.
    var barTitle: String {
        switch phase {
        case .starting: "Starting…"
        case .recording(let seconds): showsElapsed ? Self.clock(seconds) : ""
        case .finishing: "Saving…"
        case .idle, .unavailable: isProcessing ? "…" : ""
        }
    }

    /// The first line of the menu.
    var headline: String {
        switch phase {
        case .unavailable: "Can’t record · check permissions in Settings"
        case .idle: "Ready to record"
        case .starting: "Starting · opening microphone and Mac audio"
        case .recording(let seconds): "Recording · \(Self.clock(seconds))"
        case .finishing: "Saving the recording…"
        }
    }

    /// The line about the live transcript, only while recording.
    var streamLine: String? {
        guard isRecording else { return nil }
        if let stopsIn { return "No sound for a while · stopping in \(Self.clock(stopsIn))" }
        if quiet { return "Quiet for a while" }
        switch stream {
        case nil: return nil
        case "live": return "Transcribing live"
        case "off": return "Live transcript: listening"
        case "degraded": return "Live transcript partly connected · audio is still recording"
        default: return "Live transcript reconnecting · audio is still recording"
        }
    }

    /// The line about a finished meeting being processed.
    var pipelineLine: String? {
        switch pipeline {
        case nil: nil
        case .transcribing(let title, let queued):
            (queued > 0 ? "Transcribing \(title) · \(queued) waiting" : "Transcribing \(title)")
                + (quitsWhenDone ? " · quits when done" : "")
        case .writingNotes(let title): "Writing notes for \(title)" + (quitsWhenDone ? " · quits when done" : "")
        case .failed(let title): "Transcription failed · \(title)"
        }
    }

    var toggleTitle: String {
        switch phase {
        case .recording: "Stop recording"
        case .starting: "Starting recording…"
        case .finishing, .idle, .unavailable: "Start recording…"
        }
    }

    var canToggle: Bool {
        switch phase {
        case .idle, .recording, .finishing: true
        case .starting, .unavailable: false
        }
    }

    /// Spoken for the status item, which is otherwise only an icon.
    var spoken: String {
        var parts = ["Quilla"]
        switch phase {
        case .unavailable: parts.append("recording unavailable")
        case .idle: if !isProcessing { parts.append("ready to record") }
        case .starting: parts.append("starting a recording")
        case .recording(let seconds):
            parts.append("recording, \(seconds / 60) minute\(seconds / 60 == 1 ? "" : "s")")
            if stopsIn != nil {
                parts.append("about to stop because of silence")
            } else if quiet {
                parts.append("quiet for a while")
            }
        case .finishing: parts.append("saving the recording")
        }
        if isProcessing { parts.append("writing notes") }
        return parts.joined(separator: ", ")
    }

    static func clock(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        let tail = "\(s < 10 ? "0" : "")\(s)"
        return h > 0 ? "\(h):\(m < 10 ? "0" : "")\(m):\(tail)" : "\(m):\(tail)"
    }
}
