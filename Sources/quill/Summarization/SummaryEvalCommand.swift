import ArgumentParser
import Foundation

/// `quill summary-eval`: read, or with --send try, the summary request for
/// a built-in synthetic meeting. Without --send nothing leaves the machine.
/// With it, only the invented sample text is sent, to the summary provider
/// configured in Settings (or the one named), so real output can be judged
/// without a real meeting.
struct SummaryEval: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "summary-eval",
        abstract: "Show the summary request for a built-in synthetic meeting, or send it with --send."
    )

    @Option(help: "Which synthetic meeting: customer, standup, spanish, sound-check, hostile.")
    var sample = "customer"

    @Option(help: "Template id: general, one-on-one, standup, interview, customer-call, brainstorm, or one of your own.")
    var template = "general"

    @Flag(help: "Include the sample's handwritten-style notes, to judge enhanced notes.")
    var notes = false

    @Option(help: "Provider to send to with --send (xai or anthropic). Defaults to the one in Settings.")
    var provider: String?

    @Option(help: "Model to use with --send. Defaults to the one in Settings.")
    var model: String?

    @Flag(help: "Send the synthetic sample to the provider and print what comes back. This is a billed request.")
    var send = false

    static func destination(provider: String?, configured: SummaryDestination, send: Bool) throws -> SummaryDestination {
        if let provider {
            guard let named = SummaryDestination(rawValue: provider), named != .disabled else {
                throw ValidationError("Provider must be xai or anthropic.")
            }
            return named
        }
        guard configured == .disabled else { return configured }
        guard !send else { throw ValidationError("Summaries are off. Choose --provider xai or --provider anthropic to send this sample.") }
        return .xai
    }

    func run() throws {
        guard let sample = SummarySamples.sample(sample) else {
            throw ValidationError("Unknown sample. Choose one of: \(SummarySamples.all.map(\.id).joined(separator: ", ")).")
        }
        guard let template = SummaryTemplates.template(template) else {
            throw ValidationError("Unknown template. Choose one of: \(SummaryTemplates.all().map(\.id).joined(separator: ", ")).")
        }
        let destination = try Self.destination(provider: provider, configured: Config.summaryDestination(), send: send)
        let request = SummarySamples.request(
            sample, template: template, notes: notes, destination: destination,
            model: model ?? Config.summaryModelResolved(for: destination))
        print(SummarySamples.preview(request))
        guard send else {
            print("\nNothing was sent. Add --send to send this synthetic sample to "
                + "\(MeetingPolicy.name(destination.rawValue)) (\(request.model)).")
            return
        }
        print("\nSending the synthetic sample to \(MeetingPolicy.name(destination.rawValue)) (\(request.model))…\n")
        let result = Locked<Result<Summarizer.Output, any Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        let start = Date()
        Task.detached {
            do {
                let output = try await Summarizer.summarize(request)
                result.withLock { $0 = .success(output) }
            } catch {
                result.withLock { $0 = .failure(error) }
            }
            done.signal()
        }
        done.wait()
        switch result.withLock({ $0 }) {
        case .success(let output): print(SummarySamples.report(output, seconds: Date().timeIntervalSince(start)))
        case .failure(let error):
            FileHandle.standardError.write(Data("summary-eval failed: \(error)\n".utf8))
            throw ExitCode(1)
        case nil: throw ExitCode(1)
        }
    }
}
