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
        /// False for a meeting recorded before providers were pinned: it goes
        /// to the provider chosen in Settings now.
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
        let recorded = (try? JSONSerialization.jsonObject(with: meta.snapshot) as? [String: Any])?["summary_destination"] as? String
        if let recorded {
            guard let pin = SummaryDestination(rawValue: recorded), pin != .disabled else { throw .recordedWithoutSummaries }
            guard current != .disabled else { throw .summariesOff }
            guard pin == current else { throw .provider(recorded: pin, current: current) }
        } else {
            guard current != .disabled else { throw .summariesOff }
        }
        guard hasKey(current) else { throw .noKey(current) }
        return Plan(destination: current, model: model(current), pinned: recorded != nil,
                    replaces: FileManager.default.fileExists(atPath: dir.appendingPathComponent("summary.md").path),
                    revision: meta.revision)
    }

    /// Write a new summary under a plan made moments ago. The meeting is
    /// checked again before anything is sent and again when the reply
    /// arrives; a summary that fails leaves the current one exactly as it
    /// was. `template` nil keeps the meeting's own choice.
    static func run(in dir: URL, template: SummaryTemplate? = nil, plan: Plan,
                    generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output = Summarizer.summarize(_:)) async -> SummaryRun.Result {
        guard let meta = try? SessionMeta.read(from: dir), meta.revision == plan.revision, meta.isCurrent(in: dir),
              meta.isPublished(in: dir), let transcript = try? Transcript.read(dir) else {
            return SummaryRun.Result(log: ["summary not regenerated: the meeting changed"])
        }
        if let template { SummaryTemplates.remember(template.id, in: dir) }
        var result = await SummaryRun.run(
            transcript, in: dir, meta: meta.snapshot, revision: plan.revision, destination: plan.destination,
            model: plan.model, template: template, archive: true, generate: generate,
            isCurrent: { meta.isCurrent(in: dir) })
        result.log.insert("regenerating summary with \(plan.destination.rawValue)/\(plan.model)", at: 0)
        return result
    }
}
