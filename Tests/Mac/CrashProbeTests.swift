import AVFoundation
import Foundation
import Testing

@Test func measureCAFReadbackAfterKillingTheWriter() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("CrashProbe.swift")
    let binary = dir.appendingPathComponent("writer")
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = ["swiftc", "-parse-as-library", source.path, "-o", binary.path]
    try compiler.run()
    compiler.waitUntilExit()
    try #require(compiler.terminationStatus == 0)

    for codec in ["aac", "pcm"] {
        let url = dir.appendingPathComponent("\(codec).caf")
        let writer = Process()
        writer.executableURL = binary
        writer.arguments = [url.path, codec]
        try writer.run()
        writer.waitUntilExit()
        try #require(writer.terminationReason == .uncaughtSignal && writer.terminationStatus == SIGKILL)
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try #require(bytes > 0)
        var frames: Int64 = 0
        var peak: Float = 0
        var reported: Int64 = -1
        do {
            let reader = try AVAudioFile(forReading: url)
            reported = reader.length
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 4_096))
            while frames < 1_500_000 {
                try reader.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                frames += Int64(buffer.frameLength)
                if let channel = buffer.floatChannelData?[0] {
                    for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channel[i])) }
                }
            }
        } catch {
            print("KILLED-CAF codec=\(codec) readError=\((error as NSError).code)")
        }
        print("KILLED-CAF codec=\(codec) bytes=\(bytes) written=1441792 reported=\(reported) decoded=\(frames) peak=\(peak)")
    }
}
