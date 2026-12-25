import Foundation

/// Writing a new summary for a meeting that already has a transcript, because
/// the person asked for it: a retry after a failure, a different template, or
/// a first summary for a meeting that never got one. It is only ever an
/// explicit action on one meeting, it runs under that recording's pinned
/// provider, and the summary it replaces is kept beside the new one.
enum SummaryRegeneration {
    /// Why a meeting cannot be given a new summary, in words for the person.
    enum Refusal: Error, Equatable, LocalizedError {
        case unreadable
        case recording
        case noTranscript
        case recordOnly
        case recordedWithoutSummaries
        case pinUnreadable
        case consentNeeded(SummaryDestination)
        case summariesOff
        case provider(recorded: SummaryDestination, current: SummaryDestination)
        case noKey(SummaryDestination)

        var errorDescription: String? {
            switch self {
            case .unreadable: "This meeting’s details can’t be read."
            case .recording: "This meeting is still being recorded or was interrupted."
            case .noTranscript: "This meeting has no transcript to summarize yet."
            case .recordOnly: "This meeting was recorded without transcription or summaries."
            case .recordedWithoutSummaries: "This meeting was recorded with summaries turned off."
            case .pinUnreadable: "This meeting’s summary setting can’t be read, so its transcript is not sent anywhere."
            case .consentNeeded(let provider):
                "This meeting was recorded before Quilla remembered a provider for it. Confirm sending its transcript to "
                    + "\(SummaryRegeneration.name(provider)) first."
            case .summariesOff: "Summaries are turned off in Settings."
            case .provider(let recorded, let current):
                "This meeting’s summaries go to \(SummaryRegeneration.name(recorded)), and Settings now uses "
                    + "\(SummaryRegeneration.name(current)). Switch back to \(SummaryRegeneration.name(recorded)) to write a new summary."
            case .noKey(let provider): "No API key for \(SummaryRegeneration.name(provider)). Add one in Settings."
            }
        }
    }

    /// What will happen if the person goes ahead.
    struct Plan: Equatable, Sendable {
        let destination: SummaryDestination
        let model: String
        /// False for a meeting with no recorded provider (recorded before
        /// providers were pinned, or recovered locally). Such a meeting is
        /// sent only after the person confirms this provider for it, and the
        /// engine records that consent.
        let pinned: Bool
        let replaces: Bool
        let revision: UUID?

        /// One sentence to show before sending anything.
        var confirmation: String {
            "Sends this meeting’s transcript to \(SummaryRegeneration.name(destination)) (\(model))."
                + (replaces ? " The current summary is kept as summary.previous.md." : "")
        }
    }

    static func name(_ destination: SummaryDestination) -> String {
        switch destination {
        case .xai: "xAI"
        case .anthropic: "Anthropic"
        case .disabled: "no provider"
        }
    }

    /// Check a meeting against its pins without sending or writing anything.
    static func plan(for dir: URL, current: SummaryDestination = Config.summaryDestination(),
                     model: (SummaryDestination) -> String = Config.summaryModelResolved(for:),
                     hasKey: (SummaryDestination) -> Bool = { Config.apiKey($0.rawValue) != nil }) throws(Refusal) -> Plan {
        guard let meta = try? SessionMeta.read(from: dir) else { throw .unreadable }
        guard meta.isCurrent(in: dir) else { throw .recording }
        guard meta.policy != .recordOnly else { throw .recordOnly }
        guard meta.isPublished(in: dir), let transcript = try? Transcript.read(dir),
              transcript.segments.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) else { throw .noTranscript }
        // The pin is read from the file itself: a key that is present but
        // null, not a string or not a provider this build knows is a pin that
        // cannot be honoured, never the same as no pin.
        guard let json = try? JSONSerialization.jsonObject(with: meta.snapshot) as? [String: Any] else { throw .unreadable }
        let pinned = json.keys.contains("summary_destination")
        if pinned {
            guard let recorded = json["summary_destination"] as? String,
                  let pin = SummaryDestination(rawValue: recorded) else { throw .pinUnreadable }
            guard pin != .disabled else { throw .recordedWithoutSummaries }
            guard current != .disabled else { throw .summariesOff }
            guard pin == current else { throw .provider(recorded: pin, current: current) }
        } else {
            guard current != .disabled else { throw .summariesOff }
        }
        guard hasKey(current) else { throw .noKey(current) }
        return Plan(destination: current, model: model(current), pinned: pinned,
                    replaces: FileManager.default.fileExists(atPath: dir.appendingPathComponent("summary.md").path),
                    revision: meta.revision)
    }

    /// Write a new summary under a plan the person was just shown. The plan
    /// is not trusted: it is made again here from the meeting as it is now,
    /// and anything that differs (a resumed recording, another provider in
    /// Settings, a changed pin) stops the run before anything is sent. A
    /// meeting with no recorded provider also needs `consented`, which the
    /// engine sets only from its record that the person confirmed this
    /// provider for this meeting's text. The meeting is checked once more
    /// when the reply arrives, and a summary that fails leaves the current
    /// one exactly as it was. `template` nil keeps the meeting's own choice.
    static func run(in dir: URL, template: SummaryTemplate? = nil, plan: Plan, consented: Bool = false,
                    current: SummaryDestination = Config.summaryDestination(),
                    model: (SummaryDestination) -> String = Config.summaryModelResolved(for:),
                    hasKey: (SummaryDestination) -> Bool = { Config.apiKey($0.rawValue) != nil },
                    generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output = Summarizer.summarize(_:)) async -> SummaryRun.Result {
        guard let fresh = try? self.plan(for: dir, current: current, model: model, hasKey: hasKey), fresh == plan,
              let meta = try? SessionMeta.read(from: dir), meta.revision == fresh.revision,
              let transcript = try? Transcript.read(dir) else {
            return SummaryRun.Result(log: ["summary not regenerated: the meeting or its settings changed"])
        }
        guard fresh.pinned || consented else {
            return SummaryRun.Result(log: ["summary not regenerated: \(Refusal.consentNeeded(fresh.destination).localizedDescription)"])
        }
        if let template { SummaryTemplates.remember(template.id, in: dir) }
        var result = await SummaryRun.run(
            transcript, in: dir, meta: meta.snapshot, revision: fresh.revision, destination: fresh.destination,
            model: fresh.model, template: template, archive: true, generate: generate,
            isCurrent: { meta.isCurrent(in: dir) })
        result.log.insert("regenerating summary with \(fresh.destination.rawValue)/\(fresh.model)", at: 0)
        return result
    }
}
