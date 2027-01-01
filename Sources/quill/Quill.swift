import AppKit
import ArgumentParser
import Foundation

@main
struct Quill: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Meeting recorder + transcriber. Records mic and system audio as two tracks, transcribes via xAI cloud (default) or on-device parakeet, then summarizes with an LLM.",
        subcommands: [Run.self, Doctor.self, Install.self, MCPCommand.self, SummaryEval.self],
        defaultSubcommand: Run.self
    )
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Open Quilla and run the recorder (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    @Flag(help: "Run without opening the meetings window at login.")
    var background = false

    @Flag(help: "Open the meeting library for reading only: no recording, processing, syncing or changes to the recordings folder.")
    var browse = false

    static func startsHidden(background: Bool, arguments: [String], parent: pid_t) -> Bool {
        background || (parent == 1 && Array(arguments.dropFirst()) == ["run"])
    }

    func run() throws {
        // ArgumentParser invokes run() on the main thread; promote that fact
        // to the type system so AppKit calls are cleanly isolated.
        try MainActor.assumeIsolated { try runMain() }
    }

    @MainActor
    private func runMain() throws {
        let hidden = Self.startsHidden(background: background, arguments: CommandLine.arguments, parent: getppid())
        guard let lock = try Relaunch.lock() else {
            if !hidden {
                DistributedNotificationCenter.default().postNotificationName(
                    MacApplication.reopen, object: nil, userInfo: nil, deliverImmediately: true)
            }
            FileHandle.standardError.write(Data("quill is already running; using the existing recorder\n".utf8))
            return
        }
        if browse { EngineAccess.enterBrowseOnly() }
        if background && !browse && !MacKeychain.sandboxed { LaunchAgent.trimLogs() }
        let root = Config.resolveRoot(cliOverride: out)

        // Non-blocking: permissions prompt on first recording, so warnings at
        // startup are informational, not fatal. Browsing skips them: they
        // create the configured folders.
        let checks = browse ? [] : DoctorReport.run(recordingsRoot: root)
        if !DoctorReport.allOK(checks) {
            FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
            DoctorReport.print(checks)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let controller = AppController(root: root, ready: !browse && DoctorReport.allOK(checks))
        let delegate = MacApplication(library: controller.library, background: hidden)
        let settings = SettingsWindow(rootOverride: out != nil)
        settings.recordingsRoot = root
        settings.canSave = { [weak controller] in controller?.canSaveSettings == true }
        settings.onSave = { [weak controller] in controller?.settingsSaved() }
        delegate.openSettings = { settings.show() }
        FirstRunWindow.openAtLaunch(hidden: hidden) { [weak controller] in controller?.canSaveSettings == true }
        controller.onSettings = { [weak delegate] in delegate?.showSettings() }
        delegate.prepareToQuit = { controller.prepareToQuit() }
        controller.onShow = { [weak delegate] in delegate?.showLibrary() }
        controller.libraryVisible = { [weak delegate] in delegate?.window?.isVisible == true }
        app.delegate = delegate

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            FileHandle.standardError.write(Data("\nshutting down\n".utf8))
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        FileHandle.standardError.write(Data("quill up · ^C to quit\n".utf8))
        withExtendedLifetime((lock, delegate, sigint)) { app.run() }
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, system audio, and recordings folder."
    )

    func run() throws {
        let root = Config.resolveRoot(cliOverride: nil)
        let checks = DoctorReport.run(recordingsRoot: root)
        DoctorReport.print(checks)
        if let destination = Config.library().destination {
            print(LibrarySync.status(in: root, destination: destination))
        }
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

/// Owns the menu bar, the current recording session, and the elapsed-time
/// ticker. All state transitions happen on the main actor.
@MainActor
final class AppController {
    let library: MeetingLibrary
    var onShow: (() -> Void)?
    var onSettings: (() -> Void)?
    private var pendingTasks = 0
    var canSaveSettings: Bool {
        isIdle && pendingTasks == 0 && !transcription.isProcessing && dictation.state == .idle
    }

    func settingsSaved() {
        library.synced = nil
        dictation.resetEngine()
        library.failure = DoctorReport.standingNotice(replacing: library.failure, root: root)
        // Work that was waiting on a setting (an upload the server refused
        // with the old token, sync that was off) gets another try without a
        // relaunch. Only this install's own outstanding work is looked at.
        guard !library.readOnly else { return }
        pendingTasks += 1
        Task { [self, transcription, root] in
            defer { pendingTasks -= 1 }
            await transcription.resumePending(root: root)
        }
    }
    var libraryVisible: () -> Bool = { false }
    private let root: URL
    let menuBar = MenuBarController()
    private let transcription = TranscriptionCoordinator()
    private let dictation = DictationController()
    private let start = RecordingStart()
    private let hotKey = GlobalHotKey()
    private var hotKeyRegistered = true
    private var session: RecordingSession?
    /// The one description of the recorder that the menu bar shows.
    private var status = RecorderStatus() {
        didSet { if status != oldValue { menuBar.show(status) } }
    }
    private var ticker: Timer?
    private var levelTimer: Timer?
    private var microphoneMeter = LevelMeter()
    private var systemMeter = LevelMeter()
    /// True while the transcription queue has work — dictation stays out of
    /// the way of the meeting pipeline entirely (recording OR processing).
    private var transcriptionActive = false
    /// True while a session's tracks start in the background — `session` is
    /// still nil, but the mic is being opened.
    private var starting = false
    /// No session recording or starting — the gate for every new start.
    private var isIdle: Bool { session == nil && !starting && quitWait == nil }
    /// Quit was asked for while a start was in flight.
    private var quitAfterStart = false
    /// The wait between a Quit that could not happen at once and its answer.
    private var quitWait: Task<Void, Never>?

    /// Idle-meeting handling (streaming sessions only): blink the menu icon
    /// after this much silence on both tracks, hard-stop after the longer
    /// threshold — an idle meeting leaves a WebSocket connection open and a
    /// red recording indicator burning for nothing.
    private var silence = SilenceWatch()
    private var silenceWarned = false
    /// Whether another app had the microphone open when last checked.
    private var meetingAppOnMicrophone = false
    private var microphoneChecked = Date.distantPast
    private var microphoneCheck: Task<Void, Never>?
    private let detectsMeetings = Config.meetingDetectEnabled()
    /// How long a stopped meeting stays resumable from the menu.
    private static let resumeWindow: TimeInterval = 30 * 60
    private var idleTimer: Timer?
    /// Last stopped session, offered as "Resume last meeting" in the menu.
    private var resumable: (dir: URL, stoppedAt: Date)?
    /// The recording's notepad; lines typed while it records carry its time.
    private var liveNotes: NotesStore?

    // Live transcript panel: persists its open/closed preference across
    // sessions within the process; refreshes once a second from the
    // streaming session's locked words.
    private var livePanel: LiveTranscriptPanel?
    private var liveRead: Task<Void, Never>?
    private var liveWanted = false
    /// Words the live views were last built from; they are rebuilt only when
    /// more have been locked.
    private var liveWords = -1

    // Meeting detection: another app holding the microphone for a sustained
    // stretch while nothing records is probably a meeting. The detector only
    // ever asks; the menu-bar blink and the prompt are how it asks.
    private var detector = MeetingDetector()
    private let prompt = MeetingPrompt()
    private let pill = RecordingPill()

    init(root: URL, ready: Bool) {
        self.root = root
        library = MeetingLibrary(root: root)
        library.openFolder = { [weak self] in self?.openFolder() }
        menuBar.onShow = { [weak self] in self?.onShow?() }
        menuBar.onSettings = { [weak self] in self?.onSettings?() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onQuit = { NSApp.terminate(nil) }
        guard ready else {
            library.readOnly = true
            library.failure = EngineAccess.browseOnly
                ? "Browsing only. Nothing here is recorded, processed, synced or changed. Quit and open Quilla normally to record."
                : Config.folders?.recordingsUnavailable == true ? Config.folders?.guidance
                : "Read-only. Check permissions and folders in Quilla → Settings (⌘,), then restart Quilla."
            menuBar.show(RecorderStatus(phase: .unavailable))
            return
        }
        library.failure = DoctorReport.standingNotice(replacing: nil, root: root)
        library.record = { [weak self] in self?.toggle() }
        library.recordNow = { [weak self] in self?.startNow() }
        RecordingHooks.offerStart = { [weak self] in self?.offerStart() }
        library.generateSummary = { [transcription] dir, template, plan in
            try await transcription.request(.summarize(template: template, plan: plan), for: dir)
        }
        library.review = { [weak self] in self?.editMeet($0) }
        library.transcribe = { [transcription] dir in try await transcription.request(.transcribe, for: dir) }
        CalendarIntegration.install(menuBar: menuBar, idle: { [weak self] in self?.isIdle == true },
                                    saved: { [weak self] in self?.library.outputChanged($0) })
        library.resume = { [weak self] in self?.resumeSession() }
        library.removed = { [weak self] dir in
            guard let self, self.resumable?.dir.standardizedFileURL == dir.standardizedFileURL else { return }
            self.resumable = nil
            self.library.resumable = nil
        }
        library.busy = { [weak self] name in
            guard let self else { return true }
            return self.pendingTasks > 0 || self.transcription.isProcessing ||
                ActiveCaptures.contains(self.root.appendingPathComponent(name, isDirectory: true))
        }
        library.titleChanged = { [transcription] dir, _ in
            let title = Notify.title(of: dir)
            Task { await transcription.titleChanged(dir, to: title) }
        }
        Notify.onOpen = { [weak self] in self?.onShow?() }
        Notify.onOpenMeeting = { [weak self] dir in self?.open(dir) }
        Notify.register(category: Self.silenceCategory, action: "keepRecording", title: "Keep Recording") { [weak self] _ in
            self?.keepRecording()
        }
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onStartNow = { [weak self] in self?.startNow() }
        menuBar.onResume = { [weak self] in self?.resumeSession() }
        menuBar.resumeLabel = { [weak self] in self?.resumeLabelText() }
        menuBar.onToggleLive = { [weak self] in self?.toggleLivePanel() }
        menuBar.onEditMeet = { [weak self] dir in self?.editMeet(dir) }
        menuBar.meetRoot = root
        menuBar.onDismissMeeting = { [weak self] in self?.dismissMeetingAsk() }
        menuBar.ignoredApps = { MeetingPrompts.ignored.sorted() }
        menuBar.onAskAgain = { app in
            var ignored = MeetingPrompts.ignored
            ignored.remove(app)
            MeetingPrompts.ignored = ignored
        }
        if detectsMeetings {
            menuBar.promptEnabled = { MeetingPrompts.enabled }
            menuBar.onTogglePrompt = { [weak self] in
                MeetingPrompts.enabled.toggle()
                if !MeetingPrompts.enabled { self?.prompt.close() }
            }
            Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkMicrophone() }
            }
        }
        menuBar.onKeepRecording = { [weak self] in self?.keepRecording() }
        LiveSignals.shared.keepRecording = { [weak self] in self?.keepRecording() }
        menuBar.pillEnabled = { RecordingPill.enabled }
        menuBar.onTogglePill = { [weak self] in
            RecordingPill.enabled.toggle()
            self?.showPillIfWanted()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.expireResume() }
        }
        menuBar.micDevices = { InputDevices.inputs().map { ($0.uid, $0.name) } }
        menuBar.selectedMicUID = { InputDevices.selectedUID }
        menuBar.onSelectMic = { [weak self] uid in
            InputDevices.selectedUID = uid
            self?.start.selectedFromMenu(uid)
        }
        hotKey.pressed = { [weak self] in self?.shortcutPressed() }
        hotKeyRegistered = hotKey.use(RecordShortcut.chosen)
        menuBar.shortcut = { [weak self] in (RecordShortcut.chosen, self?.hotKeyRegistered ?? true) }
        menuBar.onShortcut = { [weak self] choice in
            RecordShortcut.chosen = choice
            self?.hotKeyRegistered = self?.hotKey.use(choice) ?? true
        }
        // Optional features (calendar, templates) install their recording
        // hooks and notification actions here, one line each.
        SummaryFeature.install()
        Notify.configure()

        pendingTasks += 1
        Task { [self, transcription, root] in
            defer { pendingTasks -= 1 }
            await transcription.setStatusHandler { [weak self] status in
                Task { @MainActor [weak self] in
                    self?.showTranscription(status)
                }
            }
            await transcription.resumePending(root: root)
        }

        if Config.dictationEnabled() {
            dictation.canStart = { [weak self] in
                guard let self else { return true }
                return self.isIdle && !self.transcriptionActive
            }
            dictation.onStatus = { [weak self] status in
                self?.menuBar.updateDictation(status)
            }
            dictation.start()
        }
    }

    /// Stop any live session cleanly (finalizing files) and say whether the
    /// app may exit at once. When it may not, the reply to the pending
    /// termination follows from `finishBeforeQuitting`.
    func prepareToQuit() -> Bool {
        NotesStore.flushAll()
        if starting { quitAfterStart = true; return false }
        if quitWait != nil { return false }
        stopSession()
        guard QuitStep.next(handOverInFlight: pendingTasks > 0, processing: transcription.isProcessing) != .quit else {
            dictation.stop()
            return true
        }
        quitWait = Task {
            await finishBeforeQuitting()
            quitWait = nil
        }
        return false
    }

    /// Audio is already on disk. Wait for the short hand-over (the live
    /// transcript's last words and queueing the meeting), then let the user
    /// decide about a meeting whose notes are still being written.
    private func finishBeforeQuitting() async {
        let patience = Date().addingTimeInterval(15)
        while true {
            switch QuitStep.next(handOverInFlight: pendingTasks > 0 && Date() < patience,
                                 processing: transcription.isProcessing) {
            case .finishHandOver:
                try? await Task.sleep(for: .milliseconds(50))
            case .quit:
                dictation.stop()
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            case .askAboutNotesInProgress:
                let alert = NSAlert()
                alert.messageText = "Quilla is still writing notes"
                alert.informativeText = "\(status.pipelineLine ?? "A meeting is being processed"). "
                    + "Your recording is saved. If you quit now, the summary may be missing when you return."
                alert.addButton(withTitle: "Quit When Done")
                alert.addButton(withTitle: "Quit Now")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                let choice = alert.runModal()
                // The notes may have been finished while the question was up.
                let busy = transcription.isProcessing || pendingTasks > 0
                if choice == .alertSecondButtonReturn || (choice == .alertFirstButtonReturn && !busy) {
                    dictation.stop()
                    NSApp.reply(toApplicationShouldTerminate: true)
                } else {
                    NSApp.reply(toApplicationShouldTerminate: false)
                    if choice == .alertFirstButtonReturn {
                        status.quitsWhenDone = true
                        Task { await quitWhenNotesAreDone() }
                    }
                }
                return
            }
        }
    }

    /// Quit When Done: leave once nothing is being written or sent, without
    /// asking again. A recording started in the meantime calls it off.
    private func quitWhenNotesAreDone() async {
        while status.quitsWhenDone, transcription.isProcessing || pendingTasks > 0 || quitWait != nil {
            try? await Task.sleep(for: .seconds(1))
        }
        guard status.quitsWhenDone else { return }
        status.quitsWhenDone = false
        if isIdle { NSApp.terminate(nil) }
    }

    private func toggle() {
        guard !starting else { return }
        // Stopping needs no window, so it works even while a dialog is open.
        guard session == nil else { return stopSession() }
        if let dialog = NSApp.modalWindow {
            dialog.makeKeyAndOrderFront(nil)
            NSSound.beep()
            return
        }
        offerStart()
    }

    /// Show the start panel; a no-op unless a new recording could begin.
    private func offerStart() {
        guard isIdle, NSApp.modalWindow == nil else { return }
        start.show(in: root) { [weak self] options in
            guard let self, self.isIdle, NSApp.modalWindow == nil else { return }
            let name = options.name.trimmingCharacters(in: .whitespacesAndNewlines)
            // Only a choice made in the panel replaces the saved microphone, so
            // one picked from the status menu meanwhile is not undone.
            if options.mic != options.openedWithMic { InputDevices.selectedUID = options.mic }
            RecordingStart.separatesMeetSpeakers = options.meet
            self.startSession(name: name.isEmpty ? nil : name, meet: options.meet, template: options.template)
        }
    }

    /// The global shortcut: stop the recording in progress, or start one at
    /// once. It never opens a panel, because another app is in front.
    private func shortcutPressed() {
        guard !starting else { return }
        if session == nil { startNow() } else { stopSession() }
    }

    /// One keystroke: record at once with the microphone and Google Meet
    /// choice confirmed last time.
    private func startNow() {
        guard isIdle, NSApp.modalWindow == nil else { return }
        startSession(name: nil, meet: RecordingStart.separatesMeetSpeakers, confirmed: false)
    }

    private func editMeet(_ selected: URL?) {
        guard isIdle else { return }
        let dir: URL
        if let selected {
            dir = selected
        } else {
            let panel = NSOpenPanel()
            panel.directoryURL = root
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.message = "Choose a finished Google Meet recording folder."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            dir = url
        }
        guard CaptureMarker.state(in: dir) == .clear,
              let transcript = try? Transcript.read(dir), transcript.meetTrackCount != nil,
              let meta = try? SessionMeta.read(from: dir), transcript.recordingRevision == meta.revision else {
            let alert = NSAlert()
            alert.messageText = "No finished Google Meet transcript in this folder."
            alert.runModal()
            return
        }
        guard let edits = MeetSpeakerEditor.review(transcript, in: dir, player: library.beginSpeakerReview()) else { return }
        pendingTasks += 1
        Task {
            defer { pendingTasks -= 1 }
            do {
                try await transcription.saveMeetSpeakers(edits, in: dir)
                library.outputChanged(dir.lastPathComponent)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    private func startSession(name: String?, resumeInto: URL? = nil, meet: Bool = false, template: String? = nil,
                              confirmed: Bool = true) {
        guard isIdle else { return }
        start.close()
        library.failure = DoctorReport.standingNotice(replacing: nil, root: root, probeNotes: false)
        let newSession: RecordingSession
        do {
            newSession = try resumeInto.map { try RecordingSession(resumeInto: $0) }
                ?? RecordingSession(root: root, name: name, meet: meet)
        } catch RecordingSession.ResumeError.incompatiblePolicy {
            let alert = NSAlert()
            alert.messageText = "This meeting uses different processing settings."
            alert.informativeText = "Restore the original transcription and summary settings, or start a new meeting. The previous recording and notes are unchanged."
            alert.runModal()
            return
        } catch {
            startFailed(error)
            return
        }
        if let template, template != RecordingHooks.defaultTemplate() {
            RecordingHooks.templateChosen(newSession.dir, template)
        }
        // Opening the mic can block for seconds (6.2s measured on a Bluetooth
        // headset switching to its call profile), so the tracks start off the
        // main thread and the menu bar stays responsive meanwhile.
        starting = true
        library.startingDir = newSession.dir
        status.phase = .starting
        // The user is here and has just acted: the moment to ask, once, for
        // permission to show banners (a failed start is announced by one).
        Notify.askPermission()
        let resumed = resumeInto != nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try newSession.start() }
            Task { @MainActor in
                self?.didStart(newSession, resumed: resumed, confirmed: confirmed, result: result)
            }
        }
    }

    private var checkingSpace = false
    private var warnedAboutSpace = false
    private var nextSpaceCheck = ContinuousClock.now

    private func checkSpace(_ session: RecordingSession) {
        if !checkingSpace, ContinuousClock.now >= nextSpaceCheck {
            checkingSpace = true
            nextSpaceCheck = .now + .seconds(5)
            Task {
                defer { checkingSpace = false }
                let free = await Task.detached(priority: .utility) { TrackStorage.available(at: session.dir) }.value
                guard self.session === session, let free else { return }
                if free <= TrackStorage.reserve {
                    stopSession()
                    let reason = "Recording stopped because the disk is nearly full. Free space before recording again."
                    library.failure = reason
                    notifyUser(title: "quill — low disk space", body: reason)
                } else if !warnedAboutSpace, free <= TrackStorage.warning {
                    warnedAboutSpace = true
                    let warning = "Less than 1 GB free. Clear disk space now to keep recording."
                    library.failure = warning
                    notifyUser(title: "quill — low disk space", body: warning)
                }
            }
        }
    }

    private func startFailed(_ error: Error) {
        library.startingDir = nil
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            let reason = "The disk is nearly full. Free space before recording."
            library.failure = reason
            notifyUser(title: "quill — recording failed", body: reason)
            return
        }
        library.failure = "Recording couldn’t start. Check microphone, system audio and folder permissions."
        FileHandle.standardError.write(Data("recording start failed: \(error)\n".utf8))
        notifyUser(title: "Recording couldn’t start",
                   body: "Check microphone, system audio and folder permissions in Quilla.")
    }

    private func didStart(_ newSession: RecordingSession, resumed: Bool, confirmed: Bool, result: Result<Void, Error>) {
        starting = false
        defer {
            if quitAfterStart {
                quitAfterStart = false
                if prepareToQuit() { NSApp.reply(toApplicationShouldTerminate: true) }
            }
        }
        if case .failure(let error) = result {
            status.phase = .idle
            menuBar.setMeetingHint(detector.asking != nil)
            if resumed, CaptureMarker.state(in: newSession.dir) != .clear {
                resumable = nil
                library.resumable = nil
            }
            startFailed(error)
            library.refresh()
            return
        }
        session = newSession
        warnedAboutSpace = false
        nextSpaceCheck = .now
        liveNotes = NotesStore.store(for: newSession.dir)
        liveNotes?.origin = newSession.timelineStart
        LiveSignals.shared.recordOnly = newSession.policy == .recordOnly
        library.started(LocalMeeting(id: newSession.dir, started: newSession.startedAt, duration: 0,
                                     meet: newSession.meet), stream: newSession.streaming?.stateDescription)
        resumable = nil
        FileHandle.standardError.write(Data(
            "● recording\(resumed ? " (resumed)" : "")\n".utf8
        ))

        _ = detector.recordingStarted()
        menuBar.setBlinking(false)
        show(.withdraw)
        (silence, silenceWarned, liveWords) = (SilenceWatch(), false, -1)
        status.quitsWhenDone = false
        status.stream = newSession.streaming?.stateDescription
        status.phase = .recording(seconds: 0)
        showPillIfWanted()
        ticker = Self.every(1) { [weak self] in self?.tick() }
        levelTimer = Self.every(0.1) { [weak self] in self?.readLevels() }
        if session?.streaming != nil {
            idleTimer = Self.every(1) { [weak self] in self?.checkIdle() }
            if liveWanted { showLivePanel() }
        }
        menuBar.updateLiveItem(visible: session?.streaming != nil, checked: liveWanted)
        if !resumed { RecordingHooks.started(newSession.dir, confirmed) }
    }

    /// A repeating timer that keeps firing while a menu is open or a dialog
    /// is up, so a recording is never left unwatched behind one.
    private static func every(_ interval: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// The optional always-on-top indicator, while a recording is in progress.
    private func showPillIfWanted() {
        guard session != nil, RecordingPill.enabled else { return pill.close() }
        pill.show(
            stop: { [weak self] in self?.stopSession() },
            open: { [weak self] in
                self?.onShow?()
                if let live = self?.library.live { self?.library.select(live.meeting.id) }
            })
    }

    private func readLevels() {
        guard let session else { return }
        microphoneMeter.update(peak: session.mic.level.take())
        systemMeter.update(peak: session.system.level.take())
        menuBar.showLevels(microphone: microphoneMeter.value, system: systemMeter.value)
        (LiveSignals.shared.microphone, LiveSignals.shared.system) = (microphoneMeter.value, systemMeter.value)
    }

    /// Bring one meeting forward in the library, as a notification click asks.
    private func open(_ dir: URL) {
        onShow?()
        guard dir.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        library.select(dir.standardizedFileURL == library.selection?.standardizedFileURL ? library.selection : dir)
    }

    private func toggleLivePanel() {
        liveWanted.toggle()
        if liveWanted, session?.streaming != nil {
            showLivePanel()
        } else {
            livePanel?.close()
            livePanel = nil
        }
        menuBar.updateLiveItem(visible: session?.streaming != nil, checked: liveWanted)
    }

    private func showLivePanel() {
        if livePanel == nil {
            let panel = LiveTranscriptPanel()
            panel.onClose = { [weak self] in
                // Window close = uncheck the menu item.
                self?.liveWanted = false
                self?.livePanel = nil
                self?.menuBar.updateLiveItem(
                    visible: self?.session?.streaming != nil, checked: false)
            }
            livePanel = panel
        }
        livePanel?.orderFront(nil)
        liveWords = -1
        refreshLiveTranscript()
    }

    private func refreshLiveTranscript() {
        guard liveRead == nil, (library.isLive && libraryVisible()) || livePanel?.isVisible == true,
              let streaming = session?.streaming
        else { return }
        let words = streaming.lockedWordCount
        guard words != liveWords else { return }
        liveRead = Task {
            let snapshot = await Task.detached { streaming.liveSegments() }.value
            guard !Task.isCancelled else { return }
            liveRead = nil
            liveWords = words
            livePanel?.render(snapshot)
            let segments = snapshot.map {
                let ms = Int($0.start * 1000)
                return Transcript.Segment(speaker: $0.speaker, start_ms: ms, end_ms: ms, text: $0.text)
            }
            if library.live?.segments != segments { library.live?.segments = segments }
        }
    }

    /// Resume the last stopped meeting in its original folder, continuing the
    /// timeline and re-running the transcript/summary over the whole meeting.
    private func resumeSession() {
        guard let target = resumable, resumeLabelText() != nil else { return expireResume() }
        startSession(name: nil, resumeInto: target.dir)
    }

    /// Withdraw the Resume offer once its window has passed. The 30-minute
    /// timer does not run while the Mac sleeps, so this is also checked on
    /// wake and when a stale offer is clicked.
    private func expireResume() {
        if resumeLabelText() == nil { library.resumable = nil }
    }

    private func resumeLabelText() -> String? {
        guard let target = resumable, isIdle else { return nil }
        let ago = Date().timeIntervalSince(target.stoppedAt)
        guard ago < Self.resumeWindow else { return nil }
        return "Resume last meeting (\(Int(ago / 60))m ago)"
    }

    /// Ask CoreAudio which other apps have live input, off the main thread
    /// (naming a helper process can take a moment), then act on the answer.
    private func checkMicrophone() {
        guard microphoneCheck == nil else { return }
        microphoneCheck = Task {
            let apps = await Task.detached { MicActivityMonitor.meetingAppsUsingInput().map(\.name) }.value
            microphoneCheck = nil
            microphoneChecked = Date()
            meetingAppOnMicrophone = !apps.isEmpty
            if detectsMeetings { checkMeetingSignal(apps) }
        }
    }

    private func checkMeetingSignal(_ apps: [String]) {
        let ignored = MeetingPrompts.ignored
        let candidates = apps.map(MeetingDetector.displayName).filter { !ignored.contains($0) }
        show(detector.observe(apps: candidates, idle: isIdle, now: Date()))
    }

    /// Put the detector's question on screen, or take it down. The feather
    /// alternates with a red record dot and a small prompt offers Record;
    /// both go away when answered, when a recording starts, or by themselves.
    private func show(_ change: MeetingDetector.Change) {
        switch change {
        case .none:
            return
        case .ask(let app):
            askAboutMeeting(app)
        case .withdraw:
            prompt.close()
            if session == nil { menuBar.setBlinking(false) }
            menuBar.setMeetingHint(false)
            menuBar.updateMeetingDismiss(visible: false)
        }
    }

    func askAboutMeeting(_ app: String) {
        menuBar.setBlinking(true, style: .meeting)
        menuBar.setMeetingHint(true)
        menuBar.updateMeetingDismiss(visible: true)
        guard MeetingPrompts.enabled else { return }
        prompt.show(
            app: app,
            record: { [weak self] in
                guard let self, self.isIdle, NSApp.modalWindow == nil else { return }
                self.prompt.close()
                self.startNow()
            },
            notNow: { [weak self] in self?.dismissMeetingAsk() },
            never: { [weak self] in
                MeetingPrompts.ignored.insert(app)
                self?.dismissMeetingAsk()
            })
    }

    /// "Not now": stay quiet until the microphone has been free for a
    /// sustained stretch, which is the next meeting.
    func dismissMeetingAsk() {
        _ = detector.dismiss()
        show(.withdraw)
    }

    private static let silenceCategory = "silence"

    /// Silence watchdog for streaming sessions, so an idle connection and a
    /// forgotten recording do not run for hours: a quiet hint, then a visible
    /// one-minute countdown that can be overruled, then the stop.
    private func checkIdle() {
        guard let session, let idle = session.streaming?.idleSeconds else { return }
        // Know whether a call is still connected before the countdown could begin.
        if idle >= SilenceWatch.warnAfter - 20, Date().timeIntervalSince(microphoneChecked) > 10 { checkMicrophone() }
        // An answer that is missing or old counts as "a call may be connected".
        let held = meetingAppOnMicrophone || Date().timeIntervalSince(microphoneChecked) > 30
        let state = silence.observe(silentFor: idle, meetingAppOnMicrophone: held, now: Date())
        var countdown: Int?
        switch state {
        case .speaking, .quiet:
            silenceWarned = false
        case .stopping(let seconds):
            countdown = seconds
            if !silenceWarned {
                silenceWarned = true
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: "Recording stops in one minute. Choose Keep Recording to continue.",
                                                .priority: NSAccessibilityPriorityLevel.high.rawValue])
                Notify.send(title: "Recording stops in one minute",
                            body: "There has been no sound for four minutes. Choose Keep Recording to carry on.",
                            category: Self.silenceCategory)
            }
        case .stop:
            FileHandle.standardError.write(Data("auto-stop: \(Int(idle))s of silence on both tracks\n".utf8))
            stopSession()
            if resumable != nil {
                notifyUser(
                    title: "Recording stopped after five minutes of silence",
                    body: "You can resume it from Quilla for the next 30 minutes."
                )
            }
            return
        }
        menuBar.setBlinking(state != .speaking)
        status.quiet = state != .speaking
        status.stopsIn = countdown
        LiveSignals.shared.stopsIn = countdown
        library.live?.quiet = state != .speaking
    }

    /// The user overruled the silence countdown for this recording.
    private func keepRecording() {
        guard session != nil else { return }
        silence.kept = true
        (status.stopsIn, silenceWarned, LiveSignals.shared.stopsIn) = (nil, false, nil)
    }

    private func stopSession() {
        guard let session else { return }
        liveNotes?.origin = nil
        liveNotes?.flush()
        liveNotes = nil
        let saved = session.stop()
        let elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        FileHandle.standardError.write(Data(
            "○ \(saved ? "stopped" : "interrupted") · \(elapsed)\n".utf8
        ))
        self.session = nil
        ticker?.invalidate()
        ticker = nil
        idleTimer?.invalidate()
        idleTimer = nil
        levelTimer?.invalidate()
        levelTimer = nil
        (microphoneMeter, systemMeter) = (LevelMeter(), LevelMeter())
        menuBar.showLevels(microphone: 0, system: 0)
        LiveSignals.shared.reset()
        pill.close()
        menuBar.setBlinking(false)
        (status.stream, status.quiet, status.stopsIn) = (nil, false, nil)
        status.phase = saved ? .finishing : .idle
        menuBar.updateLiveItem(visible: false, checked: liveWanted)
        livePanel?.close()
        livePanel = nil
        liveRead?.cancel()
        liveRead = nil
        library.stopped(processing: saved && session.policy != .recordOnly)
        if saved {
            resumable = (dir: session.dir, stoppedAt: Date())
        } else {
            session.streaming?.cancel()
            library.resumable = nil
            let reason = session.writeFailed ? "Couldn’t write audio." : "Couldn’t save recording metadata."
            library.failure = "\(reason) Recording interrupted. Check the files in \(session.dir.lastPathComponent)."
            notifyUser(title: "Recording interrupted", body: reason)
            return
        }
        Timer.scheduledTimer(withTimeInterval: Self.resumeWindow, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.expireResume()
            }
        }

        let dir = session.dir
        // Drain streaming finals before the pipeline reads the JSONL.
        pendingTasks += 1
        Task { [transcription] in
            defer { pendingTasks -= 1 }
            await session.finishStreaming()
            await transcription.enqueue(dir, policy: session.policy)
            if status.phase == .finishing { status.phase = .idle }
        }
    }

    private func showTranscription(_ update: TranscriptionCoordinator.Status) {
        switch update {
        case .idle:
            transcriptionActive = false
            status.pipeline = nil
        case .transcribing(let name, let queued):
            transcriptionActive = true
            library.failed.remove(name)
            library.processing.insert(name)
            library.waitingForTranscription.remove(name)
            status.pipeline = .transcribing(title(name), queued: queued)
        case .written(let name):
            if case .transcribing = status.pipeline { status.pipeline = .writingNotes(title(name)) }
            library.outputChanged(name)
        case .finished(let name, let failed):
            library.processing.remove(name)
            library.waitingForTranscription.remove(name)
            if failed { library.failed.insert(name) }
            library.outputChanged(name)
        case .failed(let name):
            transcriptionActive = false
            status.pipeline = .failed(title(name))
        }
    }

    /// The meeting's title for a status line, given its folder name.
    private func title(_ folder: String) -> String {
        library.meetings.first { $0.id.lastPathComponent == folder }?.title
            ?? Notify.title(of: root.appendingPathComponent(folder, isDirectory: true))
    }

    private func tick() {
        guard let session else { return }
        checkSpace(session)
        if session.writeFailed {
            stopSession()
            return
        }
        status.stream = session.streaming?.stateDescription
        status.phase = .recording(seconds: Int(Date().timeIntervalSince(session.startedAt)))
        library.live?.elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        LiveSignals.shared.elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        library.live?.stream = session.streaming?.stateDescription
        refreshLiveTranscript()
    }

    func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}

/// Names used by prior sessions, newest first. Derived from the recordings
/// root itself (folder names embed the name), so there's no separate state
/// file to keep in sync.
enum RecentNames {
    static func list(from root: URL) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) else { return [] }
        var seen = Set<String>()
        var names: [String] = []
        // Timestamp-first folder names sort chronologically, newest first.
        for dir in entries
            .map(\.lastPathComponent)
            .sorted(by: >)
        {
            guard let name = RecordingSession.name(from: dir), !seen.contains(name) else {
                continue
            }
            seen.insert(name)
            names.append(name)
        }
        return names
    }
}
