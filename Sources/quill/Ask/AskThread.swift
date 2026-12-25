import Foundation
import Observation

/// How a conversation reaches the outside world. Everything is injected, so
/// tests run the whole flow against a scripted provider with no network.
struct AskEnvironment: Sendable {
    var state: @Sendable () -> AskProviderState
    /// The client for a provider, or nil when its key is gone.
    var answerer: @Sendable (SummaryDestination, String) -> (any AskAnswering)?
    var pause: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
}

/// One Ask conversation: the saved exchanges, the question in flight, and
/// the rules for when text may be sent. Nothing is sent except by `ask`,
/// `confirm` or `retry`, each a direct user action, and nothing is logged.
@MainActor @Observable
final class AskThread {
    enum Phase: Equatable {
        case idle
        /// Reading local files to work out what the question would send.
        case preparing
        /// Waiting for the user to approve what a library question will send.
        case confirming(AskDisclosure)
        case answering
        case failed(AskError)
    }

    struct Pending: Equatable {
        var question: String
        var answer = ""
        var refs = [AskRef: Int]()
        var disclosure = AskDisclosure()
        var provider: SummaryDestination?
        var model: String?
    }

    let scope: any AskScope
    @ObservationIgnored private let environment: AskEnvironment
    private(set) var chat: AskChat
    private(set) var pending: Pending?
    private(set) var phase = Phase.idle
    /// A local message that needs no provider: why nothing was sent.
    private(set) var notice: String?
    private(set) var unsaved = false
    /// Where a question would go, and whether this conversation may send
    /// its meeting's text there. Both are snapshots for drawing, refreshed
    /// by `refresh`; every send checks the real files and Settings again.
    private(set) var provider = AskProviderState.off
    private(set) var access = AskAccess.excluded(.unreadable)
    var draft = ""

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var prepared: (packet: AskPacket, meetings: [String]?, provider: SummaryDestination, model: String)?

    init(scope: any AskScope, environment: AskEnvironment) {
        self.scope = scope
        self.environment = environment
        chat = scope.store.read()
        refresh()
    }

    var busy: Bool { phase == .preparing || phase == .answering }

    /// Re-read Settings and the meeting's pinned policy.
    func refresh() {
        provider = environment.state()
        if case .ready(let destination, _) = provider {
            access = scope.access(chat, provider: destination)
        } else {
            access = .excluded(.unreadable)
        }
    }

    /// Ask a question: the draft, or a suggested prompt.
    func ask(_ suggestion: String? = nil) {
        let question = (suggestion ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !busy else { return }
        if case .confirming = phase { return }
        if suggestion == nil { draft = "" }
        begin(question)
    }

    /// Send again after a failure.
    func retry() {
        guard case .failed = phase, let question = pending?.question else { return }
        begin(question)
    }

    /// Approve what a library question will send.
    func confirm() {
        guard case .confirming = phase, let prepared else { return }
        answer(prepared.packet, meetings: prepared.meetings, provider: prepared.provider, model: prepared.model)
    }

    /// Stop. A partial answer is kept and marked; an unanswered question goes back to the composer.
    func stop() {
        guard let current = pending else { return }
        let answering = phase == .answering
        cancel()
        if answering, !Summarizer.sanitize(current.answer).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finish(current, stopped: true, truncated: false)
        } else {
            if draft.isEmpty { draft = current.question }
            pending = nil
            phase = .idle
        }
    }

    /// Forget the conversation. The choice to allow an older meeting stays.
    func clear() {
        cancel()
        pending = nil
        phase = .idle
        notice = nil
        chat.exchanges = []
        chat.meetings = nil
        save()
    }

    /// Allow Ask for a meeting recorded before Quilla pinned a text policy.
    func allow() {
        refresh()
        guard case .ready(let provider, _) = provider, access == .unpinned else { return }
        chat.consent = provider.rawValue
        save()
        refresh()
    }

    /// Library: also search meetings recorded before policies were pinned.
    func includeOlder(_ include: Bool) {
        chat.include_older = include ? true : nil
        save()
        if case .confirming = phase, let question = pending?.question { begin(question) }
    }

    private func cancel() {
        run += 1
        task?.cancel()
        task = nil
        prepared = nil
    }

    private func begin(_ question: String) {
        cancel()
        notice = nil
        pending = Pending(question: question)
        phase = .preparing
        let turn = run
        task = Task { [weak self] in await self?.prepare(question, turn: turn) }
    }

    private func prepare(_ question: String, turn: Int) async {
        refresh()
        switch provider {
        case .off: return fail(.off)
        case .missingKey(let provider): return fail(.missingKey(provider))
        case .ready(let provider, let model):
            let result = await scope.prepare(question, chat: chat, provider: provider)
            guard turn == run else { return }
            switch result.outcome {
            case .blocked(let access):
                let why: String
                if case .excluded(let reason) = access {
                    why = reason.explanation(provider: provider)
                } else {
                    why = "Allow Ask for this meeting first."
                }
                decline(why, question: question)
            case .nothing(let why):
                pending?.disclosure = result.disclosure
                decline(why, question: question)
            case .send(let packet):
                pending?.refs = packet.refs
                pending?.disclosure = result.disclosure
                if scope.confirms, chat.exchanges.isEmpty {
                    prepared = (packet, result.meetings, provider, model)
                    phase = .confirming(result.disclosure)
                } else {
                    answer(packet, meetings: result.meetings, provider: provider, model: model)
                }
            }
        }
    }

    private func decline(_ why: String, question: String) {
        notice = why
        if draft.isEmpty { draft = question }
        pending = nil
        phase = .idle
    }

    private func answer(_ packet: AskPacket, meetings: [String]?, provider: SummaryDestination, model: String) {
        guard let answerer = environment.answerer(provider, model) else { return fail(.missingKey(provider)) }
        if let meetings { chat.meetings = meetings }
        prepared = nil
        pending?.provider = provider
        pending?.model = model
        pending?.answer = ""
        phase = .answering
        let turn = run
        task = Task { [weak self, environment] in
            var attempt = 0
            while true {
                do {
                    var truncated = false
                    for try await event in answerer.answer(packet) {
                        guard let self, turn == self.run else { return }
                        switch event {
                        case .text(let text): self.pending?.answer += text
                        case .finished(let short): truncated = short
                        }
                    }
                    guard let self, turn == self.run, !Task.isCancelled, let done = self.pending else { return }
                    return self.finish(done, stopped: false, truncated: truncated)
                } catch {
                    guard let self, turn == self.run, !Task.isCancelled, !(error is CancellationError) else { return }
                    let failure = error as? AskError ?? .network(error.localizedDescription)
                    guard failure.transient, self.pending?.answer.isEmpty == true, attempt < 2 else { return self.fail(failure) }
                    attempt += 1
                    await environment.pause(.milliseconds(attempt == 1 ? 800 : 2_400))
                    guard turn == self.run, !Task.isCancelled else { return }
                }
            }
        }
    }

    private func fail(_ error: AskError) {
        phase = .failed(error)
    }

    private func finish(_ done: Pending, stopped: Bool, truncated: Bool) {
        let text = Summarizer.sanitize(done.answer).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return fail(.empty) }
        var exchange = AskChat.Exchange(question: done.question)
        exchange.answer = text
        exchange.provider = done.provider?.rawValue
        exchange.model = done.model
        exchange.stopped = stopped
        exchange.truncated = truncated
        exchange.citations = AskMarkup.citations(in: text) { done.refs[$0] != nil }.map {
            AskChat.Citation(meeting: $0.meeting == 0 ? nil : $0.meeting, turn: $0.turn, start_ms: done.refs[$0] ?? 0)
        }
        if !done.disclosure.sources.isEmpty { exchange.sources = done.disclosure.sources }
        if done.disclosure.sources.isEmpty, done.disclosure.turnsSent < done.disclosure.turnsTotal {
            exchange.partial = [done.disclosure.turnsSent, done.disclosure.turnsTotal]
        }
        chat.exchanges.append(exchange)
        pending = nil
        phase = .idle
        save()
    }

    private func save() {
        do {
            try scope.store.write(chat)
            unsaved = false
        } catch {
            unsaved = true
        }
    }
}
