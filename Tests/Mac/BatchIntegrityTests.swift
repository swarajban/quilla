import AVFoundation
import Foundation
import Testing
@testable import quill

@Test func conversionThatStopsEarlyIsAFailureNotAShortTrack() async throws {
    // Half a second of slack for encoder padding; anything more is a cut.
    #expect(XAISttEngine.converted(480_000, of: 480_000, sampleRate: 48_000))
    #expect(XAISttEngine.converted(456_000, of: 480_000, sampleRate: 48_000))
    #expect(!XAISttEngine.converted(455_999, of: 480_000, sampleRate: 48_000))
    #expect(!XAISttEngine.converted(0, of: 480_000, sampleRate: 48_000))
    #expect(XAISttEngine.converted(0, of: 0, sampleRate: 0))

    // A whole track written the way the recorders write it converts in full.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let track = dir.appendingPathComponent("mic.caf")
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 1]
    do {
        let file = try AVAudioFile(forWriting: track, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
        buffer.frameLength = 4_096
        for block in 0..<24 {
            for frame in 0..<4_096 {
                buffer.floatChannelData?[0][frame] = Float(sin(Double(block * 4_096 + frame) * 440 * 2 * Double.pi / 48_000)) * 0.25
            }
            try file.write(from: buffer)
        }
        file.close()
    }
    let source = try AVAudioFile(forReading: track)
    let converted = try await XAISttEngine.convertToM4A(track)
    defer { try? FileManager.default.removeItem(at: converted) }
    let result = try AVAudioFile(forReading: converted)
    #expect(source.length > 90_000)
    #expect(XAISttEngine.converted(result.length, of: source.length, sampleRate: 48_000))
}

@Test func providerErrorsNameTheStatusAndNeverTheResponse() {
    let secret = UUID().uuidString
    let cases: [(Int, String)] = [(401, "API key"), (403, "API key"), (413, "too large"), (429, "rate limited"),
                                  (503, "try again later"), (400, "HTTP 400")]
    for (status, phrase) in cases {
        let text = "\(XAISttEngine.EngineError.requestFailed(status, "Echo: \(secret)"))"
        #expect(text.contains("HTTP \(status)") && text.contains(phrase) && !text.contains(secret))
    }
}

@Test func uploadBodyOnDiskIsByteForByteTheBodyThatUsedToBeBuiltInMemory() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    for size in [0, 1, 4_095, 4_096, 4_097, 3 * 4_096 + 17] {
        let audio = dir.appendingPathComponent("track-\(size).m4a")
        try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: audio)
        for diarize in [false, true] {
            let expected = XAISttEngine.multipartBody(boundary: "synthetic", language: "en", keyTerms: ["Quilla", "Zoë"],
                                                      fileURL: audio, diarize: diarize)
            let body = try XAISttEngine.multipartFile(boundary: "synthetic", language: "en", keyTerms: ["Quilla", "Zoë"],
                                                      fileURL: audio, diarize: diarize, chunk: 4_096)
            defer { try? FileManager.default.removeItem(at: body) }
            #expect(try Data(contentsOf: body) == expected)
            #expect(String(decoding: expected.suffix(17), as: UTF8.self) == "\r\n--synthetic--\r\n")
        }
    }
    // A track that cannot be read leaves no half-written body behind.
    let before = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
        .filter { $0.hasPrefix("quill-upload-") }
    #expect(throws: (any Error).self) {
        try XAISttEngine.multipartFile(boundary: "b", language: "en", keyTerms: [], fileURL: dir.appendingPathComponent("missing.m4a"))
    }
    let after = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
        .filter { $0.hasPrefix("quill-upload-") }
    #expect(Set(after).subtracting(before).isEmpty)
}
