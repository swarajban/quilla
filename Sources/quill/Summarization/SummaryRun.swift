import Foundation
import Observation

/// One attempt to summarize one meeting, start to finish: the request, the
/// draft a reader can watch, the files on success and a short note on
/// failure. It never throws. A summary is a convenience on top of the
/// transcript, so the caller only gets lines for the meeting's log.
enum SummaryRun {
    struct Result: Equatable, Sendable {
        /// Lines for the meeting's transcribe.log.
        var log = [String]()
        var written = false
        /// The summary this one replaced, when the run was asked to keep it.
        var replaced: String?
        var failure: SummaryFailure?
    }

    /// The meetings with a summary request in flight, so one meeting never
    /// has two summaries racing to be written.
    private static let active = Locked(Set<String>())

    static func run(_ transcript: Transcript, in dir: URL, meta: Data?, revision: UUID?,
                    destination: SummaryDestination, model: String,
                    template: SummaryTemplate? = nil, archive: Bool = false, confirmedPlan: SummaryRegeneration.Plan? = nil,
                    generate: @Sendable (SummaryRequest) async throws -> Summarizer.Output,
                    isCurrent: @Sendable () -> Bool) async -> Result {
        let key = dir.standardizedFileURL.path
        guard active.withLock({ $0.insert(key).inserted }) else {
            return Result(log: ["summary already being written; not started again"])
        }
        defer { active.withLock { _ = $0.remove(key) } }
        let start = Date()
        var took: String { "\(Int(Date().timeIntervalSince(start) * 1000))ms" }
        var request = SummaryRequest.meeting(transcript, in: dir, meta: meta, destination: destination, model: model)
        if let confirmedPlan, confirmedPlan.notes != (request.notes != nil)
            || confirmedPlan.calendar != (request.context?.isEmpty == false) || !isCurrent() {
            return Result(log: ["summary not regenerated: the meeting or its settings changed"])
        }
        if let template { request.template = template }
        let custom = request.customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let draft = SummaryDrafts.Sink(dir, titled: !custom)
        defer { draft.finish() }
        request.progress = draft.update
        var result = Result()
        // If the app quits while the provider is still writing, nothing else
        // would say why this meeting has no summary. The note is replaced by
        // the real outcome below.
        let interrupted = SummaryFailure(message: "Quilla quit before this summary was finished.",
                                         kind: "interrupted", recordingRevision: revision)
        let before = SummaryFailure.read(in: dir, revision: revision)
        interrupted.write(to: dir)
        do {
            let output = try await generate(request)
            guard isCurrent() else {
                SummaryFailure.restore(before, replacing: interrupted, in: dir)
                return result
            }
            if archive { result.replaced = SummaryDocument.archive(in: dir) }
            try SummaryDocument.write(output, to: dir, revision: revision)
            SummaryFailure.clear(in: dir)
            result.written = true
            result.log = ["summary done in \(took) (\(output.provider)/\(output.model)"
                + (output.template.map { ", \($0) template" } ?? "")
                + (output.parts > 1 ? ", read in \(output.parts) parts" : "")
                + (output.truncated ? ", cut short at the provider's output limit)" : ")")]
        } catch is CancellationError {
            SummaryFailure.restore(before, replacing: interrupted, in: dir)
            result.log = ["summary cancelled after \(took)"]
        } catch {
            guard isCurrent() else {
                SummaryFailure.restore(before, replacing: interrupted, in: dir)
                return result
            }
            let known = error as? Summarizer.SummaryError
            let failure = SummaryFailure(
                message: known?.advice ?? "The summary request failed. See transcribe.log in the meeting folder.",
                kind: known.map(SummaryFailure.kind) ?? "failed", recordingRevision: revision)
            failure.write(to: dir)
            result.failure = failure
            if case .tooShort = known {
                result.log = ["summary skipped: \(error)"]
            } else {
                result.log = ["summary failed after \(took): \(error)"]
            }
        }
        return result
    }
}

/// summary.error.json: why the last attempt at a summary produced none, in
/// words for the person. Written beside the meeting when an attempt fails,
/// removed when one succeeds. It holds nothing from the meeting itself.
struct SummaryFailure: Codable, Equatable, Sendable {
    static let file = "summary.error.json"

    var message: String
    /// "key", "model", "busy", "offline", "empty", "too_short", "interrupted"
    /// or "failed".
    var kind: String
    var created_at = ISO8601DateFormatter().string(from: Date())
    var recordingRevision: UUID?

    /// Whether trying again without changing anything could work.
    var retryable: Bool { ["busy", "offline", "empty", "interrupted", "failed"].contains(kind) }

    static func kind(_ error: Summarizer.SummaryError) -> String {
        switch error {
        case .missingKey, .requestFailed(401, _), .requestFailed(403, _): "key"
        case .requestFailed(404, _), .unsupportedProvider: "model"
        case .requestFailed(429, _), .requestFailed(500...599, _): "busy"
        case .unreachable: "offline"
        case .emptyResponse, .outOfTokens: "empty"
        case .tooShort: "too_short"
        case .requestFailed: "failed"
        }
    }

    /// The note for the meeting's current revision, if its last attempt failed.
    static func read(in dir: URL, revision: UUID?) -> Self? {
        let url = dir.appendingPathComponent(file)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= 65_536,
              let data = try? Data(contentsOf: url),
              let failure = try? JSONDecoder().decode(Self.self, from: data),
              failure.recordingRevision == revision else { return nil }
        return failure
    }

    func write(to dir: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(self).write(to: dir.appendingPathComponent(Self.file), options: .atomic)
    }

    /// Put back what was there before a run that ended without an outcome,
    /// unless something else has written the note since.
    static func restore(_ before: Self?, replacing placeholder: Self, in dir: URL) {
        guard read(in: dir, revision: placeholder.recordingRevision) == placeholder else { return }
        if let before { before.write(to: dir) } else { clear(in: dir) }
    }

    static func clear(in dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(file))
    }
}

/// The summaries being written right now, for whoever is looking at one of
/// those meetings. A meeting has a draft from the moment its request starts
/// until its summary is on disk (or the attempt fails).
@MainActor @Observable
final class SummaryDrafts {
    static let shared = SummaryDrafts()

    private var drafts = [String: String]()

    /// The text so far for a meeting folder: empty while the provider is
    /// still thinking, nil when no summary is being written for it.
    func draft(for dir: URL) -> String? {
        drafts[dir.standardizedFileURL.path]
    }

    /// Feeds one meeting's draft from wherever the request runs. The reply
    /// so far is put into its stored form (sanitized, without the title
    /// line) a few times a second, not once per network chunk, off the main
    /// thread; nothing arrives after the run has finished.
    final class Sink: Sendable {
        private struct State: Sendable {
            var latest = ""
            var scheduled = false
            var finished = false
        }

        private let key: String
        private let titled: Bool
        private let state = Locked(State())

        init(_ dir: URL, titled: Bool = true) {
            self.titled = titled
            key = dir.standardizedFileURL.path
            Task { @MainActor [key, state] in
                if !state.withLock({ $0.finished }) { SummaryDrafts.shared.drafts[key] = "" }
            }
        }

        var update: @Sendable (String) -> Void {
            { [key, titled, state] text in
                let schedule = state.withLock { state -> Bool in
                    state.latest = text
                    defer { state.scheduled = true }
                    return !state.scheduled && !state.finished
                }
                guard schedule else { return }
                Task.detached(priority: .utility) {
                    try? await Task.sleep(for: .milliseconds(120))
                    let latest = state.withLock { state -> String? in
                        state.scheduled = false
                        return state.finished ? nil : state.latest
                    }
                    guard let latest else { return }
                    let shown = SummaryMarkdown.clean(latest, titled: titled).body
                    await MainActor.run {
                        if !state.withLock({ $0.finished }) { SummaryDrafts.shared.drafts[key] = shown }
                    }
                }
            }
        }

        func finish() {
            state.withLock { $0.finished = true }
            Task { @MainActor [key] in SummaryDrafts.shared.drafts[key] = nil }
        }
    }
}
