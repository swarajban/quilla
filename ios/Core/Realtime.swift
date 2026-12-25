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
    let duration: Double?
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
        var end: Int?
    }

    let offset: Int
    private var turns = [Chunk]()
    private var completed = ""
    private var locked = [Chunk]()
    private var interim: Chunk?
    private var lastLockedStart = -1
    private(set) var done = false
    private(set) var confirmedThrough = 0
    var interimText: String? { interim?.text }
    var interimStart: Int? { interim.map { offset + $0.start } }
    var interimEnd: Int? { interim?.end.map { offset + $0 } }

    init(offset: Int) { self.offset = offset }

    @discardableResult
    mutating func apply(_ event: Event) throws -> Bool {
        guard !done, event.type != "error" else { throw TranscriptionError.stream }
        let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch event.type {
        case "transcript.partial":
            guard event.text != nil else { return false }
            guard let seconds = event.start, (0...86400).contains(seconds),
                  let final = event.is_final, let end = event.speech_final else {
                throw TranscriptionError.stream
            }
            let start = Int((seconds * 1000).rounded())
            guard start > (turns.last?.start ?? -1) else { return false }
            var chunk = Chunk(start: start, text: text)
            if let duration = event.duration {
                guard (0...86400).contains(duration) else { throw TranscriptionError.stream }
                chunk.end = Int(((seconds + duration) * 1000).rounded())
            }
            let stitched = end && final && (start == locked.first?.start || start == locked.last?.start)
            let extendsRange = final && (chunk.end ?? 0) > confirmedThrough
            guard stitched || ((start >= confirmedThrough || extendsRange) && start > lastLockedStart) else {
                return false
            }
            if !final {
                guard !text.isEmpty, start >= (interim?.start ?? -1),
                      (chunk.end ?? Int.max) >= (interim?.end ?? 0) else { return false }
                interim = chunk
                return true
            }
            guard !text.isEmpty || (end && !locked.isEmpty) else { return false }
            if let end = chunk.end {
                guard end >= confirmedThrough else { return false }
                confirmedThrough = end
            }
            lastLockedStart = max(start, lastLockedStart)
            if let interim, !text.isEmpty,
               start >= interim.start || (chunk.end ?? (stitched ? Int.max : start)) > interim.start {
                self.interim = nil
            }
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
            if !text.isEmpty, let revision = reconcile(text) {
                completed = revision
                locked.removeAll()
                interim = nil
            }
            done = true
        default: return false
        }
        return true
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

    private func reconcile(_ full: String) -> String? {
        var remaining = full[...]
        var lines = [String]()
        var chunks = turns
        if let currentTurn { chunks.append(currentTurn) }
        for (index, chunk) in chunks.enumerated() {
            guard !remaining.isEmpty else { return nil }
            var end = remaining.startIndex
            for word in chunk.text.split(whereSeparator: \.isWhitespace) {
                let revised = remaining[end...].drop(while: \.isWhitespace).prefix { !$0.isWhitespace }
                guard sameWord(word, revised) else {
                    var suffix = [String]()
                    for later in chunks.dropFirst(index + 1).reversed() {
                        guard let start = matchingSuffix(later.text, in: remaining) else { break }
                        suffix.append(line(Chunk(start: later.start, text: String(remaining[start...]))))
                        remaining = remaining[..<start]
                        while remaining.last?.isWhitespace == true { remaining.removeLast() }
                    }
                    guard index + 1 + suffix.count == chunks.count, !remaining.isEmpty else { return nil }
                    let required = index < turns.count ? chunk.text : locked.map(\.text).joined(separator: " ")
                    guard remaining.split(whereSeparator: \.isWhitespace).count >= required.split(whereSeparator: \.isWhitespace).count else {
                        return nil
                    }
                    lines.append(line(Chunk(start: chunk.start, text: String(remaining))))
                    lines.append(contentsOf: suffix.reversed())
                    return lines.joined(separator: "\n")
                }
                end = revised.endIndex
            }
            lines.append(line(Chunk(start: chunk.start, text: String(remaining[..<end]))))
            remaining = remaining[end...].drop(while: \.isWhitespace)
        }
        if lines.isEmpty { return line(Chunk(start: 0, text: full)) }
        if !remaining.isEmpty { lines[lines.count - 1] += " " + remaining }
        return lines.joined(separator: "\n")
    }

    private func sameWord(_ original: Substring, _ revised: Substring) -> Bool {
        guard !revised.isEmpty else { return false }
        if original == revised { return true }
        let bare = original.filter { !$0.isPunctuation }
        return !bare.isEmpty && bare.lowercased() == revised.filter { !$0.isPunctuation }.lowercased()
    }

    private func matchingSuffix(_ turn: String, in text: Substring) -> String.Index? {
        var prefix = text
        for word in turn.split(whereSeparator: \.isWhitespace).reversed() {
            while prefix.last?.isWhitespace == true { prefix.removeLast() }
            let start = prefix.lastIndex(where: \.isWhitespace).map { prefix.index(after: $0) } ?? prefix.startIndex
            guard sameWord(word, prefix[start...]) else { return nil }
            prefix = prefix[..<start]
        }
        return prefix.endIndex
    }

    var text: String {
        guard let currentTurn else { return completed }
        return completed.isEmpty ? line(currentTurn) : completed + "\n" + line(currentTurn)
    }

    var confirmedText: String {
        var copy = self
        copy.interim = nil
        return copy.text
    }
}

@MainActor
protocol RealtimeStream: AnyObject {
    func receive() async throws -> Event
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func ping() async throws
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

    func ping() async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error { reply.resume(throwing: error) }
                else { reply.resume() }
            }
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}
