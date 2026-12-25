import AVFoundation
import Foundation
import Testing
@testable import quill

@Test func meetingTracksSurviveWriterAndCompressionKills() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let binary = dir.appendingPathComponent("writer")
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    #if arch(arm64)
    let target = "arm64-apple-macosx15.0"
    #else
    let target = "x86_64-apple-macosx15.0"
    #endif
    compiler.arguments = ["swiftc", "-parse-as-library", "-swift-version", "6", "-target", target,
                          root.appendingPathComponent("Sources/quill/Audio/TrackStorage.swift").path,
                          root.appendingPathComponent("Tests/CrashProbe.swift").path, "-o", binary.path]
    try compiler.run()
    compiler.waitUntilExit()
    try #require(compiler.terminationStatus == 0)

    func run(_ mode: String, _ url: URL) throws {
        let writer = Process()
        writer.executableURL = binary
        writer.arguments = [url.path, mode]
        try writer.run()
        writer.waitUntilExit()
        if mode == "normal" {
            try #require(writer.terminationReason == .exit && writer.terminationStatus == 0)
        } else {
            try #require(writer.terminationReason == .uncaughtSignal && writer.terminationStatus == SIGKILL)
        }
    }

    func verify(_ url: URL, channels: Int) throws {
        let reader = try AVAudioFile(forReading: url)
        let frames: Int64 = 1_441_792
        try #require(reader.length == frames && reader.processingFormat.channelCount == AVAudioChannelCount(channels))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 4096))
        var decoded: Int64 = 0
        while decoded < frames {
            try reader.read(into: buffer, frameCount: 4096)
            try #require(buffer.frameLength == 4096)
            for channel in 0..<channels {
                let data = try #require(buffer.floatChannelData?[channel])
                try #require(abs(data[0] - Float(channel - 128) / 256) < 0.001)
            }
            decoded += Int64(buffer.frameLength)
        }
        print("KILLED-CAF channels=\(channels) decoded=\(decoded) format=\(reader.fileFormat)")
    }

    let mic = dir.appendingPathComponent("mic.caf")
    let system = dir.appendingPathComponent("system.caf")
    try run("mic", mic)
    try run("stereo", system)
    try verify(mic, channels: 1)
    try verify(system, channels: 2)
    let original = try Data(contentsOf: mic)
    let outcome = try MeetingRecovery.rebuild(dir, liveTranscript: false)
    #expect(outcome.unreadableTracks.isEmpty && !outcome.wroteTranscript)
    #expect(try Data(contentsOf: mic) == original)
    #expect(WorkLedger.entry(for: dir) == nil)

    let resumed = dir.appendingPathComponent("mic.r1.caf")
    try run("normal", resumed)
    let pcm = try Data(contentsOf: resumed)
    let track = try #require(TrackStorage.ClosedTrack(resumed))
    let skipped = try track.compress(free: { _ in TrackStorage.reserve })
    #expect(!skipped)
    #expect(try Data(contentsOf: resumed) == pcm)
    try run("compress", resumed)
    #expect(try Data(contentsOf: resumed) == pcm)
    let compressed = try track.compress()
    try #require(compressed)
    try verify(resumed, channels: 1)
    #expect(try Data(contentsOf: resumed).count < pcm.count)
    #expect(try Data(contentsOf: mic) == original)
}
