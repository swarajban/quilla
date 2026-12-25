import AVFoundation
import Darwin
import Foundation

enum TrackStorage {
    static let reserve: Int64 = 128 * 1024 * 1024
    static let warning: Int64 = 1024 * 1024 * 1024

    static func available(at dir: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: dir.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    static func settings(for format: AVAudioFormat) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM,
         AVSampleRateKey: format.sampleRate,
         AVNumberOfChannelsKey: format.channelCount,
         AVLinearPCMBitDepthKey: 16,
         AVLinearPCMIsFloatKey: false,
         AVLinearPCMIsBigEndianKey: false,
         AVLinearPCMIsNonInterleaved: false]
    }

    static func open(_ url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        try AVAudioFile(forWriting: url, settings: settings(for: format),
                        commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    struct ClosedTrack: Sendable {
        let url: URL
        private let inode: UInt64
        private let bytes: Int64
        private let modified: Date

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let bytes = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            self.url = url
            self.inode = inode.uint64Value
            self.bytes = bytes.int64Value
            self.modified = modified
        }

        private var unchanged: Bool {
            guard let current = ClosedTrack(url) else { return false }
            return current.inode == inode && current.bytes == bytes && current.modified == modified
        }

        @discardableResult
        func compress(free: (URL) -> Int64? = TrackStorage.available, beforeCommit: () -> Void = {}) throws -> Bool {
            let dir = url.deletingLastPathComponent()
            guard unchanged, let space = free(dir), space > reserve, space - reserve > bytes else { return false }
            let source = try AVAudioFile(forReading: url)
            let format = source.processingFormat
            guard source.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
                  source.length > 0, format.channelCount == 1 || format.channelCount == 2 else { return false }
            let temp = dir.appendingPathComponent(".compress-\(UUID().uuidString).caf")
            defer { try? FileManager.default.removeItem(at: temp) }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatAppleLossless, AVEncoderBitDepthHintKey: 16,
                AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: format.channelCount
            ]
            let encoded = try AVAudioFile(forWriting: temp, settings: settings, commonFormat: .pcmFormatFloat32,
                                          interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768) else { return false }
            var copied: Int64 = 0
            while copied < source.length {
                if Task.isCancelled { return false }
                if copied % 1_048_576 == 0, (free(dir) ?? 0) <= reserve { return false }
                try source.read(into: buffer, frameCount: AVAudioFrameCount(min(32_768, source.length - copied)))
                guard buffer.frameLength > 0 else { return false }
                try encoded.write(from: buffer)
                copied += Int64(buffer.frameLength)
            }
            encoded.close()
            guard let output = ClosedTrack(temp), output.bytes < bytes else { return false }
            let check = try AVAudioFile(forReading: temp)
            guard check.length == copied, check.processingFormat == format,
                  let decoded = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameCapacity) else { return false }
            source.framePosition = 0
            var verified: Int64 = 0
            while verified < copied {
                if Task.isCancelled { return false }
                let count = AVAudioFrameCount(min(32_768, copied - verified))
                try source.read(into: buffer, frameCount: count)
                try check.read(into: decoded, frameCount: count)
                guard buffer.frameLength == count, decoded.frameLength == count,
                      let original = buffer.floatChannelData, let restored = decoded.floatChannelData else { return false }
                for channel in 0..<Int(format.channelCount) {
                    guard memcmp(original[channel], restored[channel], Int(count) * MemoryLayout<Float>.size) == 0
                    else { return false }
                }
                verified += Int64(count)
            }
            let handle = try FileHandle(forWritingTo: temp)
            try handle.synchronize()
            try handle.close()
            beforeCommit()
            guard !Task.isCancelled, unchanged, output.unchanged else { return false }
            return rename(temp.path, url.path) == 0
        }
    }
}
