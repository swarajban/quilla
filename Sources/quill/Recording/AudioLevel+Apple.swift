import AVFoundation

extension AudioLevel {
    /// Note the loudest of a spread of samples in a captured buffer. Safe on
    /// the capture thread: it reads the buffer in place and stores one atomic.
    func note(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let step = max(1, frames / 256)
        var loudest: Float = 0
        var index = 0
        if let samples = buffer.floatChannelData?[0] {
            while index < frames {
                loudest = max(loudest, abs(samples[index]))
                index += step
            }
        } else if let samples = buffer.int16ChannelData?[0] {
            while index < frames {
                loudest = max(loudest, abs(Float(samples[index])) / 32768)
                index += step
            }
        } else if let samples = buffer.int32ChannelData?[0] {
            while index < frames {
                loudest = max(loudest, abs(Float(samples[index])) / 2_147_483_648)
                index += step
            }
        }
        note(peak: loudest)
    }
}
