@preconcurrency import AVFoundation
import UIKit

@MainActor
final class DeviceMic: Microphone {
    private let session = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []
    private var continuation: AsyncStream<Data>.Continuation?

    func authorize() async throws {
        guard UIApplication.shared.applicationState == .active else { throw MicError.interrupted }
        if AVAudioApplication.shared.recordPermission != .granted {
            guard await AVAudioApplication.requestRecordPermission() else { throw MicError.denied }
        }
        try Task.checkCancellation()
        do {
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
        } catch {
            throw MicError.unavailable
        }
    }

    func start(onFailure: @escaping @MainActor @Sendable (Error) -> Void) throws -> AsyncStream<Data> {
        do {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            let (frames, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(300))
            let tap = try AudioTap(format: format, continuation: continuation, onFailure: onFailure)
            self.continuation = continuation
            self.engine = engine
            input.installTap(onBus: 0, bufferSize: 4096, format: format, block: tap.block)
            engine.prepare()
            try engine.start()
            for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                         Notification.Name.AVAudioEngineConfigurationChange] {
                let configurationChange = name == .AVAudioEngineConfigurationChange
                let observer = NotificationCenter.default.addObserver(
                    forName: name, object: configurationChange ? engine : nil, queue: .main
                ) { [weak self] notification in
                    if notification.name == AVAudioSession.interruptionNotification,
                       let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                       type == AVAudioSession.InterruptionType.ended.rawValue { return }
                    Task { @MainActor in
                        if self?.engine != nil { onFailure(configurationChange ? MicError.routeChanged : MicError.interrupted) }
                    }
                }
                observers.append(observer)
            }
            return frames
        } catch {
            stop()
            throw MicError.unavailable
        }
    }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        continuation?.finish()
        continuation = nil
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}

private final class AudioTap: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let continuation: AsyncStream<Data>.Continuation
    private let onFailure: @MainActor @Sendable (Error) -> Void

    init(format: AVAudioFormat, continuation: AsyncStream<Data>.Continuation,
         onFailure: @escaping @MainActor @Sendable (Error) -> Void) throws {
        guard format.sampleRate > 0, format.channelCount > 0,
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: output) else { throw MicError.unavailable }
        self.converter = converter
        self.continuation = continuation
        self.onFailure = onFailure
    }

    var block: AVAudioNodeTapBlock {
        { [self] buffer, _ in
            let capacity = ceil(Double(buffer.frameLength) * 24000 / buffer.format.sampleRate) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                                frameCapacity: AVAudioFrameCount(capacity)) else {
                fail(MicError.interrupted)
                return
            }
            var supplied = false
            let status = converter.convert(to: output, error: nil) { _, state in
                if supplied {
                    state.pointee = .noDataNow
                    return nil
                }
                supplied = true
                state.pointee = .haveData
                return buffer
            }
            guard status != .error, let channel = output.int16ChannelData?[0] else {
                fail(MicError.interrupted)
                return
            }
            if output.frameLength > 0,
               case .dropped = continuation.yield(Data(bytes: channel, count: Int(output.frameLength) * 2)) {
                fail(TranscriptionError.backlog)
            }
        }
    }

    private func fail(_ error: Error) {
        Task { @MainActor in onFailure(error) }
    }
}
