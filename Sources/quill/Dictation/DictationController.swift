import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Push-to-talk dictation: hold right option to capture, release to
/// transcribe and paste at the cursor (pasteboard + synthetic ⌘V).
/// Deliberately separate from meeting sessions — no folder, no
/// transcript.json, no summary — and refused while a meeting is recording
/// (one mic at a time).
@MainActor
final class DictationController {
    enum State {
        case idle
        case recording
        case transcribing
    }

    private(set) var state: State = .idle

    /// Menu-bar status line; nil hides it.
    var onStatus: ((String?) -> Void)?
    /// Gate checked before starting — AppController answers "no meeting in
    /// progress".
    var canStart: () -> Bool = { true }

    private let hotkey = HotkeyMonitor()
    private var mic: MicRecorder?
    private var audioURL: URL?

    // Streaming dictation (xai engine): words lock in WHILE you speak, so on
    // release the paste is a drain, not an upload. Falls back to the batch
    // transcribe of the temp file when streaming yields nothing.
    private var streamClient: StreamingSttClient?
    /// Locked words from the streaming client — written from the client's
    /// receive task, drained at paste time. Boxed so the (immutable) reference
    /// can be nonisolated while the lock guards the contents.
    nonisolated private let streamBox = StreamWordBox()
    private let streamQueue = DispatchQueue(label: "com.swarajban.quill.dictation-stream")
    /// Poll timer while waiting on Input Monitoring — permissions are usually
    /// granted from System Settings *after* first launch, so a one-shot
    /// startup failure would otherwise need a manual daemon restart.
    private var retryTimer: Timer?
    /// Prepared lazily on the first dictation and kept for the process run —
    /// parakeet's model load is far too expensive to repeat per utterance.
    private var engine: (any TranscriptionEngine)?

    private let paste: (String) -> Bool
    private let notify: (String, String) -> Void
    private let diagnostics: FileHandle

    init(
        paste: @escaping (String) -> Bool = Paster.paste,
        notify: @escaping (String, String) -> Void = notifyUser,
        diagnostics: FileHandle = .standardError
    ) {
        self.paste = paste
        self.notify = notify
        self.diagnostics = diagnostics
    }

    private func log(_ message: StaticString) {
        diagnostics.write(Data("\(message)\n".utf8))
    }

    /// Install the hotkey, retrying while permissions are pending. First
    /// launch typically fails (Input Monitoring not yet granted); the user
    /// grants it in System Settings minutes later, and the poll picks that up
    /// without a daemon restart. If macOS kills the process on grant instead,
    /// the LaunchAgent's KeepAlive brings us right back.
    func start() {
        guard !EngineAccess.browseOnly else { return }
        if Config.dictationHotkey() != "right_option" {
            log("dictation: unsupported hotkey — using right-option hold")
        }
        hotkey.onDown = { [weak self] in
            MainActor.assumeIsolated { self?.startCapture() }
        }
        hotkey.onUp = { [weak self] in
            MainActor.assumeIsolated { self?.stopCaptureAndTranscribe() }
        }
        if hotkey.start() {
            hotkeyReady()
        } else {
            hotkeyWaiting()
        }
        sweepStaleTempFiles()
    }

    /// A process kill mid-dictation strands the temp CAF (the transcribe
    /// defer never runs) — sweep leftovers at launch.
    private func sweepStaleTempFiles() {
        let tmp = FileManager.default.temporaryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: tmp.path)
        else { return }
        for name in entries where name.hasPrefix("quill-dictation-") && name.hasSuffix(".caf") {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil
        hotkey.stop()
        mic?.stop()
        mic = nil
        // Don't strand live mic audio in $TMPDIR on quit mid-dictation.
        if let url = audioURL {
            try? FileManager.default.removeItem(at: url)
            audioURL = nil
        }
        state = .idle
    }

    private func hotkeyWaiting() {
        log("dictation: waiting for Input Monitoring permission (System Settings → Privacy & Security) — retrying every 10s, no restart needed")
        onStatus?("dictation: waiting for Input Monitoring permission…")
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard CGPreflightListenEventAccess() else { return }
                if self.hotkey.start() { self.hotkeyReady() }
            }
        }
    }

    private func hotkeyReady() {
        retryTimer?.invalidate()
        retryTimer = nil
        log("dictation: right-option hold active")
        onStatus?("dictation ready — hold right option to talk")
        // Flash the hint, then hide it if dictation sits idle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, case .idle = self.state else { return }
                self.onStatus?(nil)
            }
        }
    }

    // MARK: -

    private func startCapture() {
        guard state == .idle else { return }
        guard canStart() else {
            flash("dictation unavailable — meeting pipeline busy")
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-dictation-\(UUID().uuidString).caf")
        let mic = MicRecorder()
        if Config.transcriptionStreaming(), Config.transcriptionEngine() == "xai" {
            // The client connects lazily on the first audio buffer — the
            // track's sample rate doesn't exist before engine start.
            streamBox.reset()
            mic.pcm16Sink = { [weak self] data in
                self?.streamQueue.async {
                    guard let self else { return }
                    self.dictationStreamClient()?.send(data)
                }
            }
        }
        do {
            try mic.start(writingTo: url)
        } catch {
            // MicRecorder may have already created the file before failing —
            // don't strand a partial capture.
            try? FileManager.default.removeItem(at: url)
            log("dictation: microphone start failed")
            notify("quill — dictation failed", "Couldn’t start recording. Check microphone access and the selected input.")
            return
        }
        self.mic = mic
        audioURL = url
        state = .recording
        onStatus?("● dictating · release to paste")
    }

    /// Lazily-created streaming client for the current dictation capture.
    /// Always accessed on streamQueue.
    private func dictationStreamClient() -> StreamingSttClient? {
        if let streamClient { return streamClient }
        guard let rate = mic?.streamSampleRate, rate > 0 else { return nil }
        let client = StreamingSttClient(sampleRate: rate)
        client.onLocked = { [weak self] _, words in
            self?.streamBox.append(words)
        }
        client.start()
        streamClient = client
        return client
    }

    private func stopCaptureAndTranscribe() {
        guard state == .recording else { return }
        mic?.stop()
        mic = nil
        let client = streamClient
        streamClient = nil
        guard let url = audioURL else {
            state = .idle
            onStatus?(nil)
            return
        }
        audioURL = nil
        state = .transcribing
        onStatus?("transcribing dictation…")
        Task { [weak self] in
            await self?.transcribeAndPaste(url, streamClient: client)
        }
    }

    private func transcribeAndPaste(_ url: URL, streamClient: StreamingSttClient?) async {
        // A flash must outlive the reset — clearing the status here would
        // erase it in the same main-actor turn, before it ever renders.
        var statusShown = false
        defer {
            try? FileManager.default.removeItem(at: url)
            state = .idle
            if !statusShown { onStatus?(nil) }
        }
        do {
            // Streaming fast path: words locked during speech; finish()
            // returns as soon as the server flushes the tail.
            if let streamClient {
                await streamClient.finish()
                let words = streamBox.drain()
                let text = words.map(\.text)
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    deliver(text, streamed: true)
                    return
                }
                // Streamed nothing (silence or connection trouble) — fall
                // through to the batch path against the captured file.
            }
            let engine = try await preparedEngine()
            let segments = try await engine.transcribe(url)
            let text = segments.map(\.text)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                statusShown = true
                log("dictation: no speech detected")
                flash("no speech detected")
                return
            }
            deliver(text, streamed: false)
        } catch {
            if Self.isNoSpeech(error) {
                // Silence isn't a failure — the user just didn't say anything.
                statusShown = true
                log("dictation: no speech detected")
                flash("no speech detected")
            } else {
                reportTranscriptionFailure(error)
            }
        }
    }

    func deliver(_ text: String, streamed: Bool) {
        if paste(text) {
            log(streamed ? "dictation pasted (streamed)" : "dictation pasted (batch)")
        } else {
            log("dictation: paste needs Accessibility permission — prompt shown")
            notify(
                "quill — grant Accessibility to paste",
                "Privacy & Security → Accessibility → enable quill, then dictate again"
            )
        }
    }

    func reportTranscriptionFailure(_ error: Error) {
        log("dictation: transcription failed")
        let message: String
        switch error {
        case XAISttEngine.EngineError.missingKey:
            message = "Add an xAI API key in Settings, then dictate again."
        case XAISttEngine.EngineError.requestFailed(let status, _) where status > 0:
            message = "xAI transcription failed (HTTP \(status)). Check your Settings and try again."
        default:
            message = "Couldn’t transcribe dictation. Check your transcription settings and try again."
        }
        notify("quill — dictation failed", message)
    }

    /// Empty/inaudible audio reaches us as these engine errors.
    private static func isNoSpeech(_ error: Error) -> Bool {
        if let e = error as? XAISttEngine.EngineError {
            switch e {
            case .noTranscript, .unreadableAudio: return true
            default: return false
            }
        }
        if let e = error as? ParakeetEngine.EngineError, case .unreadableAudio = e {
            return true
        }
        return false
    }

    /// Show a transient status line, cleared after a few seconds if idle.
    private func flash(_ text: String) {
        onStatus?(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, case .idle = self.state else { return }
                self.onStatus?(nil)
            }
        }
    }

    func resetEngine() {
        engine = nil
    }

    private func preparedEngine() async throws -> any TranscriptionEngine {
        if let engine { return engine }
        let engine: any TranscriptionEngine
        switch Config.transcriptionEngine() {
        case "xai":
            engine = XAISttEngine()
        default:
            engine = ParakeetEngine()
        }
        try await engine.prepare()
        self.engine = engine
        return engine
    }
}

/// Thread-safe box for words locked by a streaming dictation client.
final class StreamWordBox: @unchecked Sendable {
    private var words: [TimedWord] = []
    private let lock = NSLock()

    func append(_ new: [TimedWord]) {
        lock.lock()
        words.append(contentsOf: new)
        lock.unlock()
    }

    func drain() -> [TimedWord] {
        lock.lock()
        defer { lock.unlock() }
        let out = words
        words = []
        return out
    }

    func reset() {
        lock.lock()
        words = []
        lock.unlock()
    }
}

/// Clipboard-mediated paste at the current cursor. Requires Accessibility
/// permission for the synthetic ⌘V — without it, posted events silently
/// no-op, so preflight first and trigger the system prompt (false return)
/// rather than pretending the paste happened. The user's previous clipboard
/// string is restored after the paste lands (rich types aren't preserved).
enum Paster {
    @discardableResult
    static func paste(_ text: String) -> Bool {
        guard CGPreflightPostEventAccess() else {
            // kAXTrustedCheckOptionPrompt as a literal — the global isn't
            // concurrency-safe to reference under Swift 6.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            return false
        }
        let pasteboard = NSPasteboard.general
        let previous = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let writtenCount = pasteboard.changeCount

        // kVK_ANSI_V = 9
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cgAnnotatedSessionEventTap)
        up?.post(tap: .cgAnnotatedSessionEventTap)

        // Give the target app a beat to read the pasteboard before restoring.
        // Restore only if nothing else has written since our transcript —
        // clobbering a newer clipboard (yours or another app's) is worse than
        // leaving the transcript in place.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard pasteboard.changeCount == writtenCount else { return }
            pasteboard.clearContents()
            if let previous {
                pasteboard.setString(previous, forType: .string)
            }
        }
        return true
    }
}
