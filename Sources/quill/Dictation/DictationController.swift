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
    /// The capture being transcribed after release, so a quit removes it too.
    private var transcribingURL: URL?
    /// Backstop for a release that never arrives: no dictation runs longer.
    static let maxCaptureSeconds: TimeInterval = 300
    private var captureLimit: DispatchWorkItem?

    // Streaming dictation (xai engine): words lock in WHILE you speak, so on
    // release the paste is a drain, not an upload. Falls back to the batch
    // transcribe of the temp file when streaming yields nothing. One stream
    // per press; the audio thread talks to it directly, never to this actor.
    private var stream: DictationStream?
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
        Self.sweepStaleAudio()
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
    }

    /// A process kill mid-dictation strands the temp CAF (the transcribe
    /// defer never runs). Leftovers are removed at every launch, also when
    /// dictation has since been turned off.
    static func sweepStaleAudio(in tmp: URL = FileManager.default.temporaryDirectory) {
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
        stream?.cancel()
        stream = nil
        captureLimit?.cancel()
        captureLimit = nil
        // Don't strand live mic audio in $TMPDIR on quit mid-dictation.
        for url in [audioURL, transcribingURL].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
        audioURL = nil
        transcribingURL = nil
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
            // The stream connects lazily on the first audio buffer — the
            // track's sample rate doesn't exist before engine start.
            let stream = DictationStream(sampleRate: { [weak mic] in mic?.streamSampleRate ?? 0 })
            mic.pcm16Sink = { @Sendable in stream.send($0) }
            self.stream = stream
        }
        do {
            try mic.start(writingTo: url)
        } catch {
            // MicRecorder may have already created the file before failing —
            // don't strand a partial capture.
            try? FileManager.default.removeItem(at: url)
            stream?.cancel()
            stream = nil
            log("dictation: microphone start failed")
            notify("quill — dictation failed", "Couldn’t start recording. Check microphone access and the selected input.")
            return
        }
        self.mic = mic
        audioURL = url
        state = .recording
        onStatus?("● dictating · release to paste")
        let limit = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.captureLimitReached() }
        }
        captureLimit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxCaptureSeconds, execute: limit)
    }

    /// The key has been down for the maximum time. Far more likely its
    /// release was lost than that someone dictated for five minutes, so the
    /// capture is dropped: minutes of room audio must not be transcribed and
    /// typed into whatever has focus.
    private func captureLimitReached() {
        guard state == .recording else { return }
        log("dictation: stopped at the time limit; nothing was pasted")
        captureLimit = nil
        mic?.stop()
        mic = nil
        stream?.cancel()
        stream = nil
        if let url = audioURL { try? FileManager.default.removeItem(at: url) }
        audioURL = nil
        state = .idle
        // The key now counts as released; its real release, if it ever
        // comes, starts nothing.
        hotkey.forceUp()
        flash("dictation stopped after 5 minutes — nothing pasted")
    }

    private func stopCaptureAndTranscribe() {
        guard state == .recording else { return }
        captureLimit?.cancel()
        captureLimit = nil
        mic?.stop()
        mic = nil
        let stream = stream
        self.stream = nil
        guard let url = audioURL else {
            stream?.cancel()
            state = .idle
            onStatus?(nil)
            return
        }
        audioURL = nil
        transcribingURL = url
        state = .transcribing
        onStatus?("transcribing dictation…")
        Task { [weak self] in
            await self?.transcribeAndPaste(url, stream: stream)
        }
    }

    private func transcribeAndPaste(_ url: URL, stream: DictationStream?) async {
        // A flash must outlive the reset — clearing the status here would
        // erase it in the same main-actor turn, before it ever renders.
        var statusShown = false
        defer {
            try? FileManager.default.removeItem(at: url)
            if transcribingURL == url { transcribingURL = nil }
            state = .idle
            if !statusShown { onStatus?(nil) }
        }
        do {
            // Streaming fast path: words locked during speech; finish()
            // returns as soon as the server flushes the tail.
            if let stream {
                let words = await stream.finish()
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
        let previous = replace(pasteboard, with: text)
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
            restore(previous, to: pasteboard)
        }
        return true
    }

    /// Markers clipboard managers honor (nspasteboard.org): do not keep this
    /// entry in history, and treat it as sensitive.
    static var transient: NSPasteboard.PasteboardType { .init("org.nspasteboard.TransientType") }
    static var concealed: NSPasteboard.PasteboardType { .init("org.nspasteboard.ConcealedType") }

    /// Put `text` on `pasteboard`, marked transient, and return everything
    /// that was there (every item and type: images, files and rich text, not
    /// only plain strings) so it can be put back.
    static func replace(_ pasteboard: NSPasteboard, with text: String) -> [[String: Data]] {
        let saved = (pasteboard.pasteboardItems ?? []).map { item -> [String: Data] in
            var entry = [String: Data]()
            for type in item.types {
                if let data = item.data(forType: type) { entry[type.rawValue] = data }
            }
            return entry
        }
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data("1".utf8), forType: transient)
        item.setData(Data("1".utf8), forType: concealed)
        pasteboard.writeObjects([item])
        return saved
    }

    static func restore(_ saved: [[String: Data]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let items = saved.filter { !$0.isEmpty }.map { entry -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
}
