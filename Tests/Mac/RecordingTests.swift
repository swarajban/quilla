import Foundation
import Testing
@testable import quill

@Test func liveStatusSaysWhatIsHappeningAndWhatToExpect() {
    #expect(LiveStatus(stream: "live", quiet: false) == LiveStatus(stream: "live", quiet: false))
    #expect(LiveStatus(stream: "live", quiet: false).text == "Transcribing live")
    #expect(LiveStatus(stream: "live", quiet: false).detail == nil)
    #expect(LiveStatus(stream: nil, quiet: false).detail == "The transcript is written after you stop.")
    let audioOnly = LiveStatus(stream: nil, quiet: false, recordOnly: true)
    #expect(audioOnly.text == "Recording audio only")
    #expect(audioOnly.detail?.contains("Transcription is off") == true)
    #expect(LiveStatus(stream: "off", quiet: false).tone == .waiting)
    for stream in ["degraded", "reconnecting…", "anything new"] {
        let status = LiveStatus(stream: stream, quiet: false)
        #expect(status.tone == .attention && status.detail?.hasPrefix("Audio is still recording.") == true)
        #expect(!status.text.contains("…") && !status.text.lowercased().contains("degraded"))
    }
    for stream in [nil, "live", "reconnecting…"] {
        #expect(LiveStatus(stream: stream, quiet: true).text == "Quiet for a while")
        #expect(LiveStatus(stream: stream, quiet: true, stopsIn: 45).text == "Stopping in 0:45")
    }
    #expect(LiveStatus(stream: "live", quiet: true, stopsIn: 45).tone == .attention)
}
