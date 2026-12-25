import Foundation
import Synchronization

/// The part of a streaming speech client one dictation needs.
protocol LiveSpeechClient: AnyObject, Sendable {
    var onLocked: (Double, [TimedWord]) -> Void { get set }
    func start()
    func send(_ data: Data)
    func finish() async
    func cancel()
}

extension StreamingSttClient: LiveSpeechClient {}

/// Live transcription for one press of the dictation key. A new one is made
/// each time the key goes down, so words from one dictation can never reach
/// another, and it is safe to call from the audio thread, the socket's
/// callbacks and the main actor at once: audio and the end of audio pass
/// through one serial queue in order, and the words sit behind a lock.
final class DictationStream: Sendable {
    private struct State {
        var client: (any LiveSpeechClient)?
        var words: [TimedWord] = []
        /// No more audio is accepted and no connection will be opened.
        var closed = false
        var discarded = false
    }

    private let queue = DispatchQueue(label: "com.swarajban.quill.dictation-stream")
    private let state = Mutex(State())
    private let sampleRate: @Sendable () -> Int
    private let makeClient: @Sendable (Int) -> any LiveSpeechClient

    /// `sampleRate` is 0 until the microphone has a format; the connection
    /// opens with the first audio after that.
    init(sampleRate: @escaping @Sendable () -> Int,
         makeClient: @escaping @Sendable (Int) -> any LiveSpeechClient = { StreamingSttClient(sampleRate: $0) }) {
        self.sampleRate = sampleRate
        self.makeClient = makeClient
    }

    /// Feed pcm16 audio. Cheap and non-blocking: safe on the audio thread.
    func send(_ data: Data) {
        queue.async { self.client()?.send(data) }
    }

    /// Only ever called on `queue`.
    private func client() -> (any LiveSpeechClient)? {
        let (closed, existing) = state.withLock { ($0.closed, $0.client) }
        if closed { return nil }
        if let existing { return existing }
        let rate = sampleRate()
        guard rate > 0 else { return nil }
        let client = makeClient(rate)
        client.onLocked = { [weak self] _, words in
            self?.state.withLock { if !$0.discarded { $0.words.append(contentsOf: words) } }
        }
        // cancel() can arrive from another thread while the client is built.
        let adopted = state.withLock { state in
            if !state.closed { state.client = client }
            return !state.closed
        }
        guard adopted else { return nil }
        client.start()
        return client
    }

    /// The key came up: let audio already handed over reach the connection,
    /// wait for the provider's final words, and return everything it locked.
    /// Audio that arrives afterwards is dropped.
    func finish() async -> [TimedWord] {
        let client: (any LiveSpeechClient)? = await withCheckedContinuation { done in
            queue.async {
                done.resume(returning: self.state.withLock { state in
                    state.closed = true
                    return state.client
                })
            }
        }
        await client?.finish()
        return state.withLock { state in
            let words = state.words
            state.words = []
            state.discarded = true
            state.client = nil
            return words
        }
    }

    /// Abandon this dictation: close the connection and keep nothing.
    func cancel() {
        let client = state.withLock { state in
            let client = state.client
            state = State(closed: true, discarded: true)
            return client
        }
        client?.cancel()
    }
}
