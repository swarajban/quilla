import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum TranscriptionError: Error { case configuration, stream, backlog, timeout }

struct Event: Decodable, Sendable {
    let type: String
    let item_id: String?
    let previous_item_id: String?
    let audio_start_ms: Int?
    let delta: String?
    let transcript: String?
    let session: Session?

    struct Session: Decodable, Sendable {
        let type: String
        let audio: Audio?
        struct Audio: Decodable, Sendable {
            let input: Input
            struct Input: Decodable, Sendable {
                let format: Format?
                let turn_detection: Detection?
                let transcription: Transcription?
                struct Format: Decodable, Sendable { let type: String; let rate: Int? }
                struct Detection: Decodable, Sendable { let type: String }
                struct Transcription: Decodable, Sendable { let model: String? }
            }
        }
    }

    func validateSession() throws {
        let input = session?.audio?.input
        guard type == "session.created", session?.type == "transcription",
              input?.format?.type == "audio/pcm", input?.format?.rate == 24000,
              input?.turn_detection?.type == "server_vad",
              let model = input?.transcription?.model, !model.isEmpty else {
            throw TranscriptionError.configuration
        }
    }
}

struct Transcript {
    private struct Turn {
        var prefix = ""
        var text = ""
        var complete = false
    }

    let offset: Int
    private var turns = [String: Turn]()
    private var order = [String]()
    var pending: Bool { turns.values.contains { !$0.complete } }

    init(offset: Int) { self.offset = offset }

    mutating func apply(_ event: Event) throws {
        switch event.type {
        case "error", "conversation.item.input_audio_transcription.failed":
            throw TranscriptionError.stream
        case "input_audio_buffer.speech_started", "input_audio_buffer.committed",
             "conversation.item.input_audio_transcription.delta", "conversation.item.input_audio_transcription.completed":
            break
        default: return
        }
        guard let id = event.item_id else { throw TranscriptionError.stream }
        if turns[id] == nil {
            order.append(id)
            turns[id] = Turn()
        }
        if event.type == "input_audio_buffer.committed" {
            if let previous = event.previous_item_id, previous != id {
                order.removeAll { $0 == id }
                if turns[previous] == nil {
                    order.append(previous)
                    turns[previous] = Turn()
                }
                guard let index = order.firstIndex(of: previous) else { throw TranscriptionError.stream }
                order.insert(id, at: index + 1)
            }
        } else if let start = event.audio_start_ms {
            turns[id]?.prefix = "[\(Meeting.clock(offset + start))] "
        } else if let text = event.transcript {
            turns[id]?.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            turns[id]?.complete = true
        } else if let delta = event.delta, turns[id]?.complete == false {
            turns[id]?.text += delta
        }
    }

    var text: String {
        order.compactMap { id in
            guard let turn = turns[id] else { return nil }
            let text = turn.complete ? turn.text : turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return turn.prefix + text
        }.joined(separator: "\n")
    }
}

@MainActor
protocol RealtimeStream: AnyObject {
    func receive() async throws -> Event
    func append(_ pcm: Data) async throws
    func ping() async throws
    func close()
}

@MainActor
final class OpenAIStream: RealtimeStream {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private let task: URLSessionWebSocketTask

    static func request(secret: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
        return request
    }

    init(secret: String) {
        task = Self.session.webSocketTask(with: Self.request(secret: secret))
        task.resume()
    }

    func receive() async throws -> Event {
        let data: Data
        switch try await task.receive() {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: throw TranscriptionError.stream
        }
        return try JSONDecoder().decode(Event.self, from: data)
    }

    static func message(_ pcm: Data) throws -> String {
        let payload = ["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()]
        return String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
    }

    func append(_ pcm: Data) async throws {
        try await task.send(.string(Self.message(pcm)))
    }

    func ping() async throws {
        try await withCheckedThrowingContinuation { (pong: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error { pong.resume(throwing: error) }
                else { pong.resume() }
            }
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}
