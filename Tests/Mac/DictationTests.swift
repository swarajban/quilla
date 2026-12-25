import AppKit
import Foundation
import Testing
@testable import quill

@MainActor
struct DictationTests {
    @Test func speechGoesOnlyToPasteAfterAccessibilityRecovery() throws {
        let secret = UUID().uuidString
        let streamed = "Synthetic private phrase\npasscode: \(secret)"
        let batch = "Batch phrase: \(secret)"
        let pipe = Pipe()
        var pasted: [String] = []
        var notices: [String] = []
        var allowed = false
        let controller = DictationController(
            paste: {
                guard allowed else { return false }
                pasted.append($0)
                return true
            },
            notify: { notices.append($0 + $1) },
            diagnostics: pipe.fileHandleForWriting
        )

        controller.deliver(streamed, streamed: true)
        allowed = true
        controller.deliver(streamed, streamed: true)
        controller.deliver(batch, streamed: false)

        try pipe.fileHandleForWriting.close()
        let log = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(pasted == [streamed, batch])
        #expect(notices.count == 1)
        #expect(notices.first?.contains("Accessibility") == true)
        #expect(!notices.joined().contains(secret))
        #expect(log == """
            dictation: paste needs Accessibility permission — prompt shown
            dictation pasted (streamed)
            dictation pasted (batch)

            """)
    }

    @Test func providerAndUnderlyingErrorsStayPrivate() throws {
        let secret = UUID().uuidString
        let pipe = Pipe()
        var notices: [String] = []
        let controller = DictationController(
            paste: { _ in Issue.record("Unexpected paste"); return false },
            notify: { notices.append($0 + $1) },
            diagnostics: pipe.fileHandleForWriting
        )

        controller.reportTranscriptionFailure(XAISttEngine.EngineError.requestFailed(401, "Echo: \(secret)"))
        controller.reportTranscriptionFailure(NSError(domain: secret, code: 1))
        controller.reportTranscriptionFailure(XAISttEngine.EngineError.missingKey)

        try pipe.fileHandleForWriting.close()
        let log = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(log == String(repeating: "dictation: transcription failed\n", count: 3))
        #expect(notices.count == 3)
        #expect(!notices.joined().contains(secret))
        #expect(notices.first?.contains("HTTP 401") == true)
        #expect(notices.last?.contains("API key") == true)
    }

    @Test func pasteKeepsWhateverWasOnTheClipboardAndMarksDictationTransient() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("quilla-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let png = NSPasteboard.PasteboardType("public.png")
        let image = Data([0x89, 0x50, 0x4e, 0x47, 1, 2, 3])
        pasteboard.clearContents()
        let picture = NSPasteboardItem()
        picture.setData(image, forType: png)
        let rich = NSPasteboardItem()
        rich.setString("plain", forType: .string)
        rich.setData(Data("{\\rtf1 rich}".utf8), forType: .rtf)
        pasteboard.writeObjects([picture, rich])

        let saved = Paster.replace(pasteboard, with: "Synthetic dictation")
        let written = try #require(pasteboard.pasteboardItems)
        #expect(written.count == 1 && pasteboard.string(forType: .string) == "Synthetic dictation")
        #expect(written[0].types.contains(Paster.transient) && written[0].types.contains(Paster.concealed))
        #expect(pasteboard.data(forType: png) == nil)

        Paster.restore(saved, to: pasteboard)
        let restored = try #require(pasteboard.pasteboardItems)
        #expect(restored.count == 2)
        #expect(restored[0].data(forType: png) == image && restored[0].string(forType: .string) == nil)
        #expect(restored[1].string(forType: .string) == "plain")
        #expect(restored[1].data(forType: .rtf) == Data("{\\rtf1 rich}".utf8))
        #expect(!restored.contains { $0.types.contains(Paster.transient) })

        // An empty clipboard stays empty rather than keeping the dictation.
        pasteboard.clearContents()
        Paster.restore(Paster.replace(pasteboard, with: "Second"), to: pasteboard)
        #expect(pasteboard.pasteboardItems?.isEmpty != false)
    }

    @Test func leftoverDictationAudioIsRemovedAtLaunchEvenWithDictationOff() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let stale = tmp.appendingPathComponent("quill-dictation-\(UUID().uuidString).caf")
        let other = tmp.appendingPathComponent("quill-gap-\(UUID().uuidString).caf")
        for url in [stale, other] { try Data("synthetic".utf8).write(to: url) }
        DictationController.sweepStaleAudio(in: tmp)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }
}
