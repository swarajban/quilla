import Foundation

/// Writing a new summary for a meeting that already has a transcript, because
/// the person asked for it: a retry after a failure, a different template, or
/// a first summary for a meeting that never got one. It is only ever an
/// explicit action on one meeting. Whether the meeting's text may go to the
/// provider is not decided here: `MeetingPolicy` is asked, the same as for
/// every other feature. The summary it replaces is kept beside the new one.
enum SummaryRegeneration {
    /// Why a meeting cannot be given a new summary, in words for the person.
    enum Refusal: Error, Equatable, LocalizedError {
        /// The meeting's own recording settings do not allow it.
        case policy(MeetingPolicy.Refusal)
        case noTranscript
        case summariesOff
        case noKey(SummaryDestination)
        case browseOnly

        var errorDescription: String? {
            switch self {
            case .policy(let refusal): refusal.errorDescription
            case .noTranscript: "This meeting has no transcript to summarize yet."
            case .summariesOff: "Summaries are turned off in Settings."
            case .noKey(let provider): "No API key for \(MeetingPolicy.name(provider.rawValue)). Add one in Settings."
            case .browseOnly: EngineAccess.BrowseOnly().errorDescription
            }
        }
    }

    /// What will happen if the person goes ahead.
    struct Plan: Equatable, Sendable {
        let destination: SummaryDestination
        let model: String
        /// False for a meeting with no recorded provider (recorded before
        /// providers were pinned, or recovered locally).
        let pinned: Bool
        /// The confirmation still owed before an unpinned meeting's text may
        /// go to this provider: show `confirmation`, and when the person
        /// agrees call `MeetingPolicy.grant` with it. Nil when nothing is
        /// owed (pinned, or already confirmed for this provider).
        let consent: MeetingPolicy.Ask?
        let replaces: Bool
        let revision: UUID?
        /// Whether the person's own notes for this meeting go with it.
        var notes = false
        var calendar = false

        /// One sentence to show before sending anything.
        var confirmation: String {
            "Sends this meeting’s transcript\(notes ? " and your notes" : "") to \(MeetingPolicy.name(destination.rawValue)) (\(model))."
                + (calendar ? " Includes calendar details such as the event title and guest names." : "")
                + (replaces ? " The current summary is kept as summary.previous.md." : "")
        }

        /// The same plan apart from consent, which the person may have given
        /// since it was made.
        func matches(_ other: Plan) -> Bool {
            destination == other.destination && model == other.model && pinned == other.pinned
                && replaces == other.replaces && revision == other.revision && notes == other.notes && calendar == other.calendar
        }
    }

    /// Check a meeting without sending or writing anything.
    static func plan(for dir: URL, current: SummaryDestination = Config.summaryDestination(),
                     model: (SummaryDestination) -> String = Config.summaryModelResolved(for:),
                     hasKey: (SummaryDestination) -> Bool = { Config.apiKey($0.rawValue) != nil }) throws(Refusal) -> Plan {
        // With summaries off there is no provider to ask about, but a meeting
        // that could never be sent anywhere should still say that first.
        let decision = MeetingPolicy.decide(.text, for: dir, provider: current == .disabled ? "xai" : current.rawValue)
        if case .refused(let refusal) = decision {
            if case .pinned = refusal, current == .disabled { throw .summariesOff }
            throw .policy(refusal)
        }
        guard current != .disabled else { throw .summariesOff }
        guard let meta = try? SessionMeta.read(from: dir) else { throw .policy(.unreadable) }
        guard meta.isCurrent(in: dir) else { throw .policy(.interrupted) }
        guard meta.isPublished(in: dir), let transcript = try? Transcript.read(dir),
              transcript.segments.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) else { throw .noTranscript }
        guard hasKey(current) else { throw .noKey(current) }
        var pinned = false
        var consent: MeetingPolicy.Ask?
        switch decision {
        case .allowed(let byPin): pinned = byPin
        case .needsConsent(let ask): consent = ask
        case .refused(let refusal): throw .policy(refusal)
        }
        return Plan(destination: current, model: model(current), pinned: pinned, consent: consent,
                    replaces: FileManager.default.fileExists(atPath: dir.appendingPathComponent("summary.md").path),
                    revision: meta.revision, notes: MeetingNotes.read(in: dir) != nil,
                    calendar: Summarizer.context?(dir)?.isEmpty == false)
    }

    /// Write a new summary under a plan the person was just shown. The plan
    /// is not trusted: it is made again here from the meeting as it is now,
    /// and anything that differs (a resumed recording, another provider in
    /// Settings, a changed pin) stops the run before anything is sent. So
    /// does a confirmation that is still owed. The meeting is checked once
    /// more when the reply arrives, and a summary that fails leaves the
    /// current one exactly as it was. `template` nil keeps the meeting's
    /// own choice.
    static func run(in dir: URL, template: SummaryTemplate? = nil, plan: Plan,
                    current: SummaryDestination = Config.summaryDestination(),
                    model: (SummaryDestination) -> String = Config.summaryModelResolved(for:),
                    hasKey: (SummaryDestination) -> Bool = { Config.apiKey($0.rawValue) != nil },
                    generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output = Summarizer.summarize(_:)) async -> SummaryRun.Result {
        guard !EngineAccess.browseOnly else {
            return SummaryRun.Result(log: ["summary not regenerated: \(Refusal.browseOnly.localizedDescription)"])
        }
        guard let fresh = try? self.plan(for: dir, current: current, model: model, hasKey: hasKey), fresh.matches(plan),
              let meta = try? SessionMeta.read(from: dir), meta.revision == fresh.revision,
              let transcript = try? Transcript.read(dir) else {
            return SummaryRun.Result(log: ["summary not regenerated: the meeting or its settings changed"])
        }
        if let owed = fresh.consent {
            return SummaryRun.Result(log: ["summary not regenerated: not confirmed. \(owed.message)"])
        }
        if let template { SummaryTemplates.remember(template.id, in: dir) }
        let destination = fresh.destination
        var result = await SummaryRun.run(
            transcript, in: dir, meta: meta.snapshot, revision: fresh.revision, destination: destination,
            model: fresh.model, template: template, archive: true, confirmedPlan: fresh, generate: generate,
            isCurrent: {
                // The meeting as recorded, and still allowed to go where it is going.
                meta.isCurrent(in: dir) && MeetingPolicy.decide(.text, for: dir, provider: destination.rawValue).isAllowed
            })
        result.log.insert("regenerating summary with \(destination.rawValue)/\(fresh.model)", at: 0)
        return result
    }
}
