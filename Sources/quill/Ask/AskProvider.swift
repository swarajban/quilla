import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Something that can answer a prepared question as a stream of text.
protocol AskAnswering: Sendable {
    func answer(_ packet: AskPacket) -> AsyncThrowingStream<AskEvent, Error>
}

/// The streaming client for the two summary providers. It talks to the same
/// two hosts summaries use, through the shared HTTPClient, and logs nothing.
struct AskProvider: AskAnswering {
    let destination: SummaryDestination
    let model: String
    let apiKey: String
    /// The shared transport's configuration; tests substitute a stub protocol.
    var configuration: @Sendable () -> URLSessionConfiguration = { HTTPClient.session().configuration }

    func request(_ packet: AskPacket) throws -> URLRequest {
        guard !EngineAccess.browseOnly else { throw EngineAccess.BrowseOnly() }
        let messages = packet.messages.map { ["role": $0.role.rawValue, "content": $0.text] }
        var body: [String: Any] = ["model": model, "max_tokens": AskBudget.answer, "stream": true]
        var request: URLRequest
        switch destination {
        case .xai:
            request = URLRequest(url: URL(string: "https://api.x.ai/v1/chat/completions")!)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            body["messages"] = [["role": "system", "content": packet.system]] + messages
        case .anthropic:
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body["system"] = packet.system
            body["messages"] = messages
        case .disabled:
            throw AskError.off
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func answer(_ packet: AskPacket) -> AsyncThrowingStream<AskEvent, Error> {
        AsyncThrowingStream { continuation in
            do {
                let receiver = Receiver(decoder: AskDecoder(destination), continuation: continuation)
                let session = URLSession(configuration: configuration(), delegate: receiver, delegateQueue: nil)
                let task = session.dataTask(with: try request(packet))
                continuation.onTermination = { _ in
                    task.cancel()
                    session.invalidateAndCancel()
                }
                task.resume()
                session.finishTasksAndInvalidate()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    /// Receives the response as it arrives. URLSession calls a delegate on
    /// one serial queue, which is what makes the mutable state here safe.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private var decoder: AskDecoder
        private let continuation: AsyncThrowingStream<AskEvent, Error>.Continuation
        private var status = 200
        private var failure = Data()

        init(decoder: AskDecoder, continuation: AsyncThrowingStream<AskEvent, Error>.Continuation) {
            self.decoder = decoder
            self.continuation = continuation
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            status = (response as? HTTPURLResponse)?.statusCode ?? -1
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard status == 200 else {
                if failure.count < 16_384 { failure.append(data) }
                return
            }
            do {
                for event in try decoder.feed(data) { continuation.yield(event) }
            } catch {
                continuation.finish(throwing: error)
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if status != 200 {
                continuation.finish(throwing: AskError.http(status, AskError.detail(failure)))
            } else if let error {
                continuation.finish(throwing: (error as? URLError)?.code == .cancelled
                    ? CancellationError() : AskError.network(error.localizedDescription))
            } else {
                do {
                    for event in try decoder.end() { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}
