import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum TranscriptionError: Error { case configuration, stream, backlog, timeout }

struct XAIKey: Equatable, Sendable {
    let value: String

    init?(_ input: String, deviceToken: String?) {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key != deviceToken, key.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        value = key
    }
}

struct Event: Decodable, Sendable {
    let type: String
    let id: String?
    let text: String?
    let start: Double?
    let is_final: Bool?
    let speech_final: Bool?

    func validateSession() throws {
        guard type == "transcript.created", let id, !id.isEmpty else {
            throw TranscriptionError.configuration
        }
    }
}

struct Transcript {
    private struct Chunk {
        let start: Int
        let text: String
    }

    let offset: Int
    private var turns = [Chunk]()
    private var completed = ""
    private var locked = [Chunk]()
    private var interim: Chunk?
    private(set) var done = false

    init(offset: Int) { self.offset = offset }

    mutating func apply(_ event: Event) throws {
        guard !done, let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw TranscriptionError.stream
        }
        switch event.type {
        case "transcript.partial":
            guard let seconds = event.start, (0...86400).contains(seconds),
                  let final = event.is_final, let end = event.speech_final else {
                throw TranscriptionError.stream
            }
            let start = Int((seconds * 1000).rounded())
            guard start > (turns.last?.start ?? -1) else { return }
            let chunk = Chunk(start: start, text: text)
            if !final {
                if start > (locked.last?.start ?? -1) { interim = chunk }
                return
            }
            interim = nil
            if !text.isEmpty {
                while let last = locked.last, last.start >= start { locked.removeLast() }
                locked.append(chunk)
            }
            if end, let first = locked.first {
                let turn = Chunk(start: first.start, text: locked.map(\.text).joined(separator: " "))
                turns.append(turn)
                completed += (completed.isEmpty ? "" : "\n") + line(turn)
                locked.removeAll()
            }
        case "transcript.done":
            if !text.isEmpty {
                completed = reconcile(text)
                locked.removeAll()
                interim = nil
            }
            done = true
        default: throw TranscriptionError.stream
        }
    }

    private var currentTurn: Chunk? {
        var current = locked
        if let interim, !interim.text.isEmpty { current.append(interim) }
        guard let first = current.first else { return nil }
        return Chunk(start: first.start, text: current.map(\.text).joined(separator: " "))
    }

    private func line(_ chunk: Chunk) -> String {
        "[\(Meeting.clock(offset + chunk.start))] \(chunk.text)"
    }

    private func reconcile(_ full: String) -> String {
        var remaining = full[...]
        var lines = [String]()
        var chunks = turns
        if let currentTurn { chunks.append(currentTurn) }
        for chunk in chunks {
            guard !remaining.isEmpty else { break }
            let suffix = remaining.dropFirst(chunk.text.count)
            guard remaining.hasPrefix(chunk.text), suffix.isEmpty || suffix.first?.isWhitespace == true else {
                lines.append(line(Chunk(start: chunk.start, text: String(remaining))))
                return lines.joined(separator: "\n")
            }
            lines.append(line(chunk))
            remaining = suffix.drop(while: \.isWhitespace)
        }
        if lines.isEmpty { return line(Chunk(start: 0, text: full)) }
        if !remaining.isEmpty { lines[lines.count - 1] += " " + remaining }
        return lines.joined(separator: "\n")
    }

    var text: String {
        guard let currentTurn else { return completed }
        return completed.isEmpty ? line(currentTurn) : completed + "\n" + line(currentTurn)
    }
}

@MainActor
protocol RealtimeStream: AnyObject {
    func receive() async throws -> Event
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func close()
}

extension RealtimeStream {
    func append(_ pcm: Data) async throws {
        try await send(.data(pcm))
    }

    func endAudio() async throws {
        try await send(.string(#"{"type":"audio.done"}"#))
    }
}

@MainActor
final class XAIStream: RealtimeStream {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()
    private let task: URLSessionWebSocketTask

    static func request(key: XAIKey) -> URLRequest {
        let url = URL(string: "wss://api.grok.com/v1/stt?model=grok-voice-transcribe-2.0&sample_rate=24000&encoding=pcm&interim_results=true")!
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key.value, forHTTPHeaderField: "Authorization")
        return request
    }

    init(key: XAIKey) {
        task = Self.session.webSocketTask(with: Self.request(key: key))
        task.maximumMessageSize = 8 * 1024 * 1024
        task.resume()
    }

    func receive() async throws -> Event {
        let data: Data
        do {
            switch try await task.receive() {
            case .string(let text): data = Data(text.utf8)
            case .data(let bytes): data = bytes
            @unknown default: throw TranscriptionError.stream
            }
        } catch {
            if let response = task.response as? HTTPURLResponse, [401, 403].contains(response.statusCode) {
                throw TranscriptionError.configuration
            }
            throw TranscriptionError.stream
        }
        return try JSONDecoder().decode(Event.self, from: data)
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await task.send(message)
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}
