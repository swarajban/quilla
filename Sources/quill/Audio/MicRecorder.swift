import AVFoundation
import Foundation

/// Records the default input device to a file via AVAudioEngine, encoding AAC
/// mono. Buffers stream straight to disk — nothing is held in memory, so
/// session length is unbounded.
///
/// With voice processing on (the default), Apple's echo canceller subtracts
/// speaker playback from the mic so the system track doesn't bleed into the
/// mic track. VoiceProcessingIO is a duplex unit, not an input effect: it
/// needs a rendered output path and one explicit mono client format on both
/// sides, or it silently delivers zeroed buffers (rca-001). A first-second
/// liveness check catches routes where even the correct graph stays silent
/// and restarts capture raw.
final class MicRecorder: @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case engineStartFailed(Error)
        case fileCreationFailed(Error)
        case formatUnsupported(AVAudioFormat)

        var description: String {
            switch self {
            case .engineStartFailed(let e): return "mic engine start failed: \(e)"
            case .fileCreationFailed(let e): return "mic file creation failed: \(e)"
            case .formatUnsupported(let f): return "can't downmix mic format \(f)"
            }
        }
    }

    private var engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var url: URL?
    private var framesWritten = 0
    let writes = TrackWrites()
    private(set) var isRecording = false

    /// Optional live-consumer of the captured audio as pcm16le at the track's
    /// native sample rate — the streaming STT client. Invoked from the audio
    /// tap threads; implementations must be cheap and non-blocking.
    var pcm16Sink: ((Data) -> Void)?
    /// The mono track's sample rate once the engine graph is attached (0
    /// before). The streaming client waits for this before connecting.
    private(set) var streamSampleRate = 0
    /// Wall-clock time of the first captured buffer — the track's true start,
    /// used to offset-align the two tracks' transcript timestamps.
    private(set) var firstBufferAt: Date? {
        didSet {
            if firstBufferAt == nil {
                firstBufferUptime = nil
            } else if oldValue == nil {
                firstBufferUptime = DispatchTime.now().uptimeNanoseconds
            }
        }
    }
    /// The same moment on the clock that stands still while the Mac sleeps.
    private var firstBufferUptime: UInt64?
    let level = AudioLevel()

    // Liveness check state (voice-processing path only). Written from the tap
    // callback, read on main when deciding to fall back.
    private var livenessFrames = 0
    private var livenessPeak: Float = 0
    private var livenessSettled = false
    /// Live-transcription audio held back until the liveness check decides
    /// this capture is the real one. If it restarts raw, the file starts over
    /// at possibly another sample rate, and a stream that had already been
    /// fed would keep the abandoned second and the old rate on its clock.
    private var heldForSink: [Data] = []
    /// Set when the zero-frame watchdog trips: skip the menu selection and
    /// bind the system default instead — a dead selected device must never
    /// silently cost a meeting's mic track.
    private var forceDefaultDevice = false
    private var frameWatchdog: DispatchWorkItem?

    // Staying alive across device changes. The engine stops itself when the
    // input device or its sample rate changes; `resumeCapture` rebuilds it
    // and keeps writing the same file at the track's original rate.
    private var trackFormat: AVAudioFormat?
    private var liveness = CaptureLiveness()
    private var livenessTimer: DispatchSourceTimer?
    private var routeObserver: NSObjectProtocol?
    /// The engine a restart replaced, kept until the next restart or stop.
    /// An engine must not be released from inside its own configuration
    /// change notification; holding it here keeps that from ever happening.
    private var retiredEngine: AVAudioEngine?
    /// Set on the tap thread the moment voice processing is found silent, so
    /// no later callback of that capture writes or feeds anything while the
    /// restart to raw capture is on its way.
    private var voiceAbandoned = false
    private static let livenessInterval = 2.0

    /// Start capturing the mic, encoding AAC into `url` (use a .caf extension).
    /// Until the writer closes, even a nonempty file can report zero frames.
    func start(writingTo url: URL) throws {
        guard !isRecording else { return }
        self.url = url
        try attach(voiceProcessing: Config.micVoiceProcessing())
        isRecording = true
        armFrameWatchdog()
        armLiveness()
    }

    /// Every two seconds while recording: if no audio has arrived for a few
    /// seconds, rebuild the capture. Covers changes the engine never reports
    /// (sleep and wake, a device that vanishes) as well as those it does.
    private func armLiveness() {
        liveness = CaptureLiveness()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.livenessInterval, repeating: Self.livenessInterval)
        timer.setEventHandler { [weak self] in self?.checkLiveness() }
        timer.resume()
        livenessTimer = timer
    }

    private func checkLiveness() {
        guard isRecording, !writes.failed else { return }
        switch liveness.sample(frames: framesWritten, elapsed: Self.livenessInterval) {
        case .none:
            break
        case .recovered:
            FileHandle.standardError.write(Data("mic: audio is flowing again\n".utf8))
        case .restart:
            resumeCapture(reason: "no audio for \(Int(liveness.stalledFor))s")
        case .restartAndWarn:
            resumeCapture(reason: "no audio for \(Int(liveness.stalledFor))s")
            notifyUser(
                title: "quill — microphone stopped",
                body: "No audio is arriving from the microphone. The recording continues and your side resumes when an input is available."
            )
        }
    }

    /// The engine reported a hardware change. It has stopped itself unless
    /// the change did not concern it.
    private func routeChanged() {
        guard isRecording, !writes.failed, !engine.isRunning, liveness.restartForRouteChange() else { return }
        resumeCapture(reason: "input device or format changed")
    }

    private func observeRouteChanges() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        // The engine posts this from its own internal queue and must not be
        // torn down from inside the handler: only hop to the main queue here.
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async { self.routeChanged() }
        }
    }

    /// Rebuild the engine on whatever input exists now and keep appending to
    /// the open track. Raw capture only: the track keeps its sample rate
    /// (converted when the device's differs) and the time lost is filled with
    /// silence so later speech stays on the meeting's clock. If it fails the
    /// recording goes on without the microphone and the next check retries.
    private func resumeCapture(reason: String) {
        guard isRecording, let file, let trackFormat else { return }
        FileHandle.standardError.write(Data("mic: \(reason) — restarting capture\n".utf8))
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        // With no input device at all, asking a new engine for its input
        // node can raise an exception rather than fail.
        guard !InputDevices.inputs().isEmpty else {
            FileHandle.standardError.write(Data("mic: no input device right now\n".utf8))
            return
        }
        retiredEngine = engine
        engine = AVAudioEngine()
        observeRouteChanges()
        let input = engine.inputNode
        applySelectedDevice(to: input)
        let inputFormat = input.outputFormat(forBus: 0)
        // No input device at all reports an empty format; installing a tap
        // on it raises an exception.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let resumed = ResumedTrack(recorder: self, file: file, input: inputFormat, track: trackFormat) else {
            FileHandle.standardError.write(Data("mic: no usable input right now\n".utf8))
            return
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [level] buffer, _ in
            level.note(buffer)
            resumed.write(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
            FileHandle.standardError.write(Data(
                "mic: resumed on \(activeDeviceName ?? "system default") input=\(inputFormat)\n".utf8))
        } catch {
            input.removeTap(onBus: 0)
            FileHandle.standardError.write(Data("mic: restart failed: \(error)\n".utf8))
        }
    }

    /// Called on the tap thread by a resumed capture: append converted audio
    /// and feed the live transcription sink, as the original taps do.
    fileprivate func append(_ samples: [Float], silentFrames: Int, to file: AVAudioFile, format: AVAudioFormat) {
        guard self.file === file else { return }
        if firstBufferAt == nil { firstBufferAt = Date() }
        do {
            var remaining = silentFrames
            while remaining > 0 {
                let count = min(remaining, 8192)
                try write([Float](repeating: 0, count: count), to: file, format: format)
                remaining -= count
            }
            try write(samples, to: file, format: format)
        } catch {
            FileHandle.standardError.write(Data("mic track write failed: \(error)\n".utf8))
        }
    }

    private func write(_ samples: [Float], to file: AVAudioFile, format: AVAudioFormat) throws {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { channel.update(from: base, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        try writes.write { try file.write(from: buffer) }
        framesWritten += samples.count
        if let sink = pcm16Sink, let pcm = Self.int16Data(from: buffer) { sink(pcm) }
    }

    /// Seconds the Mac has been awake since the track's first buffer, and
    /// frames written so far.
    fileprivate var trackClock: (elapsed: Double, frames: Int)? {
        guard let first = firstBufferUptime else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        return (now > first ? Double(now - first) / 1e9 : 0, framesWritten)
    }

    /// Three seconds in, tap callbacks should have delivered ~100k frames. If
    /// NONE arrived (a selected-but-dead device — seen with the Jabra SPEAK
    /// 410 binding successfully then never producing), restart the capture on
    /// the system default mic so the meeting still gets a mic track.
    private func armFrameWatchdog() {
        frameWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRecording, self.framesWritten == 0, !self.writes.failed else { return }
            FileHandle.standardError.write(Data(
                "mic: no frames 3s in — retrying with system default device\n".utf8
            ))
            self.fallBackToDefaultDevice()
        }
        frameWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: item)
    }

    private func fallBackToDefaultDevice() {
        guard isRecording, url != nil else { return }
        forceDefaultDevice = true
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        file = nil
        do {
            try attach(voiceProcessing: false)
            notifyUser(
                title: "quill — mic not responding",
                body: "The selected microphone delivered no audio; recording continues on the system default mic."
            )
        } catch {
            writes.fail()
            FileHandle.standardError.write(Data(
                "mic: system-default fallback also failed: \(error)\n".utf8
            ))
            isRecording = false
        }
    }

    /// Stop capturing and finalize the file. Idempotent.
    func stop() {
        guard isRecording else { return }
        isRecording = false
        frameWatchdog?.cancel()
        frameWatchdog = nil
        livenessTimer?.cancel()
        livenessTimer = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        retiredEngine = nil
        forceDefaultDevice = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        file = nil
        // Frame count at stop diagnoses "selected mic delivered silence" vs
        // "no audio flowed at all" without holding anything in memory.
        FileHandle.standardError.write(Data("mic: wrote \(framesWritten) frames\n".utf8))
        if framesWritten == 0 {
            FileHandle.standardError.write(Data((
                "mic: ZERO frames — the selected device is not delivering audio; "
                    + "pick another input in the quill menu\n"
            ).utf8))
        }
        framesWritten = 0
    }

    // MARK: -

    /// Name of the device actually bound for this capture (nil = system
    /// default), for the post-start log line.
    private var activeDeviceName: String?

    /// Honor the menu-bar mic selection: point the input node's audio unit at
    /// the chosen device before any format negotiation. A vanished device
    /// (unplugged since selection) or a rejected bind falls back to the
    /// system default.
    private func applySelectedDevice(to input: AVAudioInputNode) {
        activeDeviceName = nil
        guard !forceDefaultDevice else { return }
        guard let uid = InputDevices.selectedUID,
              let device = InputDevices.inputs().first(where: { $0.uid == uid })
        else { return }
        if InputDevices.isMutedByClosedLid(device) {
            FileHandle.standardError.write(Data(
                "mic: \(device.name) is off while the lid is closed — using system default\n".utf8
            ))
            return
        }
        var id = device.id
        guard let audioUnit = input.audioUnit else {
            FileHandle.standardError.write(Data(
                "mic: input audio unit unavailable — using system default\n".utf8
            ))
            return
        }
        let err = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if err == noErr {
            activeDeviceName = device.name
        } else {
            FileHandle.standardError.write(Data(
                "mic: couldn't bind \(device.name) (err \(err)) — using system default\n".utf8
            ))
        }
    }

    /// Build the engine graph, create the AAC file, and start capture. Called
    /// once at start, and a second time (voiceProcessing: false) if the
    /// liveness check trips.
    private func attach(voiceProcessing: Bool) throws {
        engine = AVAudioEngine()
        let input = engine.inputNode

        var voice = voiceProcessing
        if voice {
            do {
                try input.setVoiceProcessingEnabled(true)
                // The live voice unit makes macOS treat the session like a
                // call and duck all other audio — meetings played through the
                // speakers would get quieter the moment recording starts.
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                FileHandle.standardError.write(Data(
                    "warning: mic voice processing unavailable (\(error)) — recording raw mic\n".utf8
                ))
                voice = false
            }
        }
        // After the voice-processing block on purpose: enabling VP replaces
        // the input node's backing unit (AUHAL → VoiceProcessingIO), so a
        // device bind made earlier is silently discarded.
        applySelectedDevice(to: input)
        let inputFormat = input.outputFormat(forBus: 0)

        // One explicit mono client format. With voice processing this is the
        // Voice I/O boundary format on both sides of the duplex unit — never
        // accept the inherited multichannel route format (a 9-channel device
        // yielded digital silence). Raw capture downmixes to the same shape;
        // speech models want one channel anyway.
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw RecorderError.formatUnsupported(inputFormat)
        }
        streamSampleRate = Int(monoFormat.sampleRate)
        trackFormat = monoFormat

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: monoFormat.sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        do {
            file = try AVAudioFile(
                forWriting: url!,
                settings: settings,
                commonFormat: monoFormat.commonFormat,
                interleaved: monoFormat.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }

        if voice {
            // Complete the duplex graph: VoiceProcessingIO must render to an
            // output device or the input side never produces audio. The mixer
            // has no sources — nothing is monitored or played — its connection
            // exists solely to give the unit a formatted output path.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: monoFormat)
            livenessFrames = 0
            livenessPeak = 0
            livenessSettled = false
            voiceAbandoned = false
            heldForSink = []
            installVoiceTap(on: input, format: monoFormat)
        } else {
            try installRawTap(on: input, inputFormat: inputFormat, monoFormat: monoFormat)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            file = nil
            throw RecorderError.engineStartFailed(error)
        }

        observeRouteChanges()
        let report = "mic: \(activeDeviceName ?? "system default") "
            + "voiceProcessing=\(input.isVoiceProcessingEnabled) "
            + "input=\(input.outputFormat(forBus: 0)) tap=\(monoFormat)\n"
        FileHandle.standardError.write(Data(report.utf8))
    }

    /// Voice-processing path: the unit converts to the mono client format
    /// itself, so tapped buffers write straight to the file. Tracks signal
    /// peak over the first second — an unsupported route (device pair, macOS
    /// AUVPAggregate defects) delivers callbacks full of digital zeros, and
    /// the only recovery is restarting raw.
    private func installVoiceTap(on input: AVAudioInputNode, format: AVAudioFormat) {
        let checkFrames = Int(format.sampleRate)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, !self.voiceAbandoned, let file = self.file else { return }
            if self.firstBufferAt == nil { self.firstBufferAt = Date() }
            self.level.note(buffer)

            if !self.livenessSettled {
                let frames = Int(buffer.frameLength)
                if let data = buffer.floatChannelData?[0] {
                    for i in 0..<frames {
                        self.livenessPeak = max(self.livenessPeak, abs(data[i]))
                    }
                }
                self.livenessFrames += frames
                if self.livenessFrames >= checkFrames {
                    self.livenessSettled = true
                    if self.livenessPeak == 0 {
                        self.voiceAbandoned = true
                        DispatchQueue.main.async { self.fallBackToRaw() }
                        return
                    }
                }
            }

            do {
                try self.writes.write { try file.write(from: buffer) }
                self.framesWritten += Int(buffer.frameLength)
            } catch {
                FileHandle.standardError.write(Data("mic track write failed: \(error)\n".utf8))
            }
            if let sink = self.pcm16Sink, let pcm = Self.int16Data(from: buffer) {
                if self.livenessSettled {
                    for held in self.heldForSink { sink(held) }
                    self.heldForSink = []
                    sink(pcm)
                } else {
                    self.heldForSink.append(pcm)
                }
            }
        }
    }

    /// Raw path: tap at the device's native format and downmix to mono. Same
    /// sample rate on both sides, so the one-shot convert applies.
    private func installRawTap(
        on input: AVAudioInputNode,
        inputFormat: AVAudioFormat,
        monoFormat: AVAudioFormat
    ) throws {
        guard let converter = AVAudioConverter(from: inputFormat, to: monoFormat) else {
            throw RecorderError.formatUnsupported(inputFormat)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self, let file = self.file else { return }
            if self.firstBufferAt == nil { self.firstBufferAt = Date() }
            self.level.note(buffer)
            guard let mono = AVAudioPCMBuffer(
                pcmFormat: monoFormat,
                frameCapacity: buffer.frameCapacity
            ) else { return }
            do {
                try self.writes.write {
                    try converter.convert(to: mono, from: buffer)
                    try file.write(from: mono)
                }
                self.framesWritten += Int(mono.frameLength)
            } catch {
                FileHandle.standardError.write(Data("mic track write failed: \(error)\n".utf8))
            }
            if let sink = self.pcm16Sink, let pcm = Self.int16Data(from: mono) {
                sink(pcm)
            }
        }
    }

    /// Float32 [-1,1] → pcm16le for the streaming wire format. ~4096-frame
    /// buffers, so a plain loop is microseconds on the render thread.
    static func int16Data(from buffer: AVAudioPCMBuffer) -> Data? {
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return nil }
        var out = Data(count: frames * 2)
        out.withUnsafeMutableBytes { raw in
            guard let dst = raw.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<frames {
                let clamped = max(-1.0, min(1.0, channel[i]))
                dst[i] = Int16((clamped * 32767).rounded())
            }
        }
        return out
    }

    /// The voice-processing route delivered a full second of digital silence:
    /// tear the engine down and restart raw, discarding the silent prefix so
    /// the track's timestamps start at real audio.
    private func fallBackToRaw() {
        guard isRecording, !writes.failed else { return }
        FileHandle.standardError.write(Data(
            "warning: voice processing delivered silence — restarting mic raw\n".utf8
        ))
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        file = nil
        firstBufferAt = nil
        // The silent second is discarded with its file; the track starts over.
        framesWritten = 0
        heldForSink = []
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
        do {
            try attach(voiceProcessing: false)
        } catch {
            writes.fail()
            FileHandle.standardError.write(Data(
                "mic raw fallback failed: \(error)\n".utf8
            ))
            file = nil
        }
    }
}

/// One resumed stretch of the microphone track: downmixes the new device's
/// buffers to mono, brings them to the track's sample rate and appends them.
/// Owned by its tap; everything here runs on that tap's thread.
private final class ResumedTrack: @unchecked Sendable {
    private weak var recorder: MicRecorder?
    private let file: AVAudioFile
    private let track: AVAudioFormat
    private let mono: AVAudioFormat
    private let downmix: AVAudioConverter
    private var resampler: MonoResampler
    private var started = false

    init?(recorder: MicRecorder, file: AVAudioFile, input: AVAudioFormat, track: AVAudioFormat) {
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate,
                                       channels: 1, interleaved: false),
              let downmix = AVAudioConverter(from: input, to: mono) else { return nil }
        self.recorder = recorder
        self.file = file
        self.track = track
        self.mono = mono
        self.downmix = downmix
        resampler = MonoResampler(from: input.sampleRate, to: track.sampleRate)
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        guard let recorder,
              let single = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameCapacity) else { return }
        do {
            try downmix.convert(to: single, from: buffer)
        } catch {
            return
        }
        guard let channel = single.floatChannelData?[0], single.frameLength > 0 else { return }
        var samples = [Float]()
        samples.reserveCapacity(Int(Double(single.frameLength) / resampler.step) + 2)
        resampler.process(UnsafeBufferPointer(start: channel, count: Int(single.frameLength)), into: &samples)
        var silent = 0
        if !started {
            started = true
            if let clock = recorder.trackClock {
                silent = TrackGap.silentFrames(elapsed: clock.elapsed, framesWritten: clock.frames,
                                               incoming: samples.count, sampleRate: track.sampleRate)
            }
        }
        recorder.append(samples, silentFrames: silent, to: file, format: track)
    }
}
