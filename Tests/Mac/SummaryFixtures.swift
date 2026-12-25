import Foundation
import Testing
@testable import quill

/// A synthetic meeting suite for the summary pipeline. Every word here is
/// invented; none of it comes from a real recording.
enum SummaryFixtures {
    static func segments(_ lines: [(String, String)], every seconds: Int = 8) -> [Transcript.Segment] {
        SummarySamples.segments(lines, every: seconds)
    }

    static func transcript(_ segments: [Transcript.Segment]) -> Transcript {
        Transcript(engine: "synthetic", model: "synthetic", created_at: "2026-06-04T16:00:00Z", segments: segments)
    }

    static func request(_ segments: [Transcript.Segment], template: SummaryTemplate = .general) -> SummaryRequest {
        var request = SummaryRequest(transcript: transcript(segments), destination: .xai, model: "synthetic")
        request.template = template
        request.started = ISO8601DateFormatter().date(from: "2026-06-04T16:00:00Z")
        request.timeZone = TimeZone(identifier: "America/Chicago")!
        return request
    }

    static let customer = SummarySamples.customer
    static let standup = SummarySamples.standup
    static let soundCheck = SummarySamples.soundCheck
    static let spanish = SummarySamples.spanish
    static let injection = SummarySamples.injection

    /// Too little to send anywhere.
    static let tiny = segments([("me", "Hello? Can you hear me?")])

    static func long(hours: Double) -> [Transcript.Segment] {
        SummarySamples.long(hours: hours)
    }

    static let japanese = segments(Array(repeating: ("them", "来週の木曜日に中庭の上映会の音響を確認します。予算は九万円で、雨の場合は会場を変更します。"), count: 40))

    /// What a well-behaved provider writes for the customer call.
    static let customerReply = """
    # Harbor Street pilot and ledger sync

    ## Summary
    The Harbor Street pilot is going well apart from a three-hour weekly CSV export. The customer would roll out to all six stores if a direct ledger sync existed.

    ## Decisions
    - The pilot continues at Harbor Street through the end of July.

    ## Action items
    - **You**: Send the draft ledger sync spec (due Tuesday)
    - **You**: Ask the hardware team whether the scanners work in the cold room
    - Paste-free export for Mina

    ## Open questions
    - Do the scanners work in the cold room?

    ## Weekly export
    - Mina spends about three hours every Friday pasting the CSV into the ledger by hand.

    ## Budget
    - About nine thousand for this year; Priya signs off on anything above five.
    """
}

/// A provider that never leaves the process: it records what it was sent and
/// answers from a script.
actor ScriptedProvider: TextCompleting {
    struct Call: Sendable {
        let system: String
        let user: String
    }

    private(set) var calls = [Call]()
    private let reply: @Sendable (Call, Int) throws -> String

    init(_ reply: @escaping @Sendable (Call, Int) throws -> String) {
        self.reply = reply
    }

    init(reply: String) {
        self.reply = { _, _ in reply }
    }

    func complete(system: String, user: String, progress: (@Sendable (String) -> Void)?) throws -> Completion {
        let call = Call(system: system, user: user)
        calls.append(call)
        let text = try reply(call, calls.count)
        progress?(String(text.prefix(text.count / 2)))
        progress?(text)
        return Completion(text: text)
    }
}

/// A network that never leaves the process: it records each request and
/// answers with a status and the body in the pieces a test chooses.
final class ScriptedTransport: ChatTransport {
    struct Reply: Sendable {
        var status = 200
        var retryAfter: Double?
        var chunks = [Data]()

        static func stream(_ lines: [String], every size: Int = 23) -> Self {
            let body = Data((lines.joined(separator: "\n\n") + "\n\n").utf8)
            return Self(chunks: stride(from: 0, to: body.count, by: size).map { body.subdata(in: $0..<min($0 + size, body.count)) })
        }

        static func json(_ status: Int = 200, _ object: [String: Any], retryAfter: Double? = nil) -> Self {
            Self(status: status, retryAfter: retryAfter, chunks: [try! JSONSerialization.data(withJSONObject: object)])
        }
    }

    private let sent = Recorder<URLRequest>()
    private let reply: @Sendable (Int) throws -> Reply

    init(_ reply: @escaping @Sendable (Int) throws -> Reply) {
        self.reply = reply
    }

    var requests: [URLRequest] { sent.values }
    var bodies: [[String: Any]] {
        requests.map { (try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any]) ?? [:] }
    }
    var streamed: [Bool] { bodies.map { $0["stream"] as? Bool == true } }

    func send(_ request: URLRequest, onData: (@Sendable (Data) -> Void)?) async throws -> ChatResponse {
        sent.add(request)
        let reply = try reply(requests.count)
        var response = ChatResponse(status: reply.status, retryAfter: reply.retryAfter)
        for chunk in reply.chunks {
            response.body.append(chunk)
            if reply.status == 200 { onData?(chunk) }
        }
        return response
    }
}

/// Collects values from callbacks that may run anywhere.
final class Recorder<Value: Sendable>: Sendable {
    private let stored = Locked([Value]())
    var values: [Value] { stored.withLock { $0 } }
    func add(_ value: Value) { stored.withLock { $0.append(value) } }
}
