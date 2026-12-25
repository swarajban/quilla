import AVFoundation
import Darwin
import Foundation

@main
struct CrashProbe {
    static func main() throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let mode = CommandLine.arguments[2]
        if mode == "compress" {
            _ = try TrackStorage.ClosedTrack(url)?.compress(beforeCommit: { kill(getpid(), SIGKILL) })
            return
        }
        let channels: AVAudioChannelCount = mode == "stereo" ? 2 : 1
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels)!
        let writer = try TrackStorage.open(url, format: format)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096)!
        buffer.frameLength = 4_096
        for block in 0..<352 {
            for channel in 0..<Int(channels) {
                for frame in 0..<4_096 {
                    buffer.floatChannelData![channel][frame] = Float((block * 4_096 + frame + channel) % 256 - 128) / 256
                }
            }
            try writer.write(from: buffer)
        }
        if mode == "normal" {
            writer.close()
            return
        }
        withExtendedLifetime(writer) {
            kill(getpid(), SIGKILL)
        }
    }
}
