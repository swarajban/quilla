import Foundation

/// Decides when to ask "record this meeting?". Another app holding the
/// microphone for a sustained stretch while nothing is being recorded is the
/// calendar-free sign of a meeting. It only ever asks: recording starts when
/// the user says so. One ask per stretch of microphone use, which ends only
/// after the microphone has been free for several minutes, so muting and
/// unmuting during a call does not ask again.
struct MeetingDetector: Equatable, Sendable {
    static let sustain: TimeInterval = 30
    static let askLifetime: TimeInterval = 120
    static let episodeEnd: TimeInterval = 300

    enum Change: Equatable, Sendable {
        case none
        /// Show the question for this app.
        case ask(String)
        /// Take the question down.
        case withdraw
    }

    /// The app the question on screen is about.
    private(set) var asking: String?
    private var askedAt: Date?
    private var busySince: Date?
    private var candidate: String?
    private var freeSince: Date?
    /// This stretch was asked about, answered, or recorded; stay quiet.
    private var settled = false

    /// Feed the apps currently using the microphone (ignored ones removed)
    /// and whether the recorder is idle.
    mutating func observe(apps: [String], idle: Bool, now: Date) -> Change {
        var change = Change.none
        if let askedAt, now.timeIntervalSince(askedAt) > Self.askLifetime {
            change = withdraw()
        }
        guard let app = apps.first else {
            busySince = nil
            candidate = nil
            let since = freeSince ?? now
            freeSince = since
            guard now.timeIntervalSince(since) >= Self.episodeEnd else { return change }
            let asked = asking != nil
            self = MeetingDetector()
            freeSince = since
            return asked ? .withdraw : change
        }
        freeSince = nil
        // A call that overlaps a recording is settled: stopping the recording
        // while it goes on must not ask to record it.
        if !idle { settled = true }
        guard !settled else { return change }
        if candidate != app {
            candidate = app
            busySince = now
        }
        let since = busySince ?? now
        busySince = since
        guard now.timeIntervalSince(since) >= Self.sustain else { return change }
        settled = true
        asking = app
        askedAt = now
        return .ask(app)
    }

    /// The user answered "not now": stay quiet until the next meeting.
    mutating func dismiss() -> Change {
        settled = true
        return withdraw()
    }

    /// A recording started, by any route.
    mutating func recordingStarted() -> Change {
        settled = true
        return withdraw()
    }

    private mutating func withdraw() -> Change {
        guard asking != nil else { return .none }
        asking = nil
        askedAt = nil
        return .withdraw
    }

    /// Names as people say them.
    static func displayName(_ app: String) -> String {
        switch app {
        case "zoom.us": "Zoom"
        case "Microsoft Teams (work or school)", "Microsoft Teams classic": "Microsoft Teams"
        default: app
        }
    }
}

/// Apps the user never wants to be asked about.
enum MeetingPrompts {
    private static let key = "meetingPromptIgnoredApps"
    private static let enabledKey = "showsMeetingPrompt"

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var ignored: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: key) }
    }
}
