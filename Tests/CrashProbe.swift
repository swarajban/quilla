import AVFoundation
import Darwin
import Foundation

@main
struct CrashProbe {
    static func main() throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let pcm = CommandLine.arguments[2] == "pcm"
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        var settings: [String: Any] = [
            AVFormatIDKey: pcm ? kAudioFormatLinearPCM : kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 1
        ]
        if pcm {
            settings[AVLinearPCMBitDepthKey] = 16
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = false
            settings[AVLinearPCMIsNonInterleaved] = false
        }
        let writer = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096)!
        buffer.frameLength = 4_096
        for block in 0..<352 {
            for frame in 0..<4_096 {
                buffer.floatChannelData![0][frame] = Float((block * 4_096 + frame) % 256 - 128) / 256
            }
            try writer.write(from: buffer)
        }
        withExtendedLifetime(writer) {
            kill(getpid(), SIGKILL)
        }
    }
}
