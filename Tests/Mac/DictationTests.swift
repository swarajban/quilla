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
}
