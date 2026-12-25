import AppKit
import SwiftUI
import Testing
@testable import quill

@MainActor @Test func readerSaysWhyThereIsNothingToShowAndOffersTheEngineAction() async throws {
    typealias Plan = ReaderNextStep.Plan
    let ask = MeetingPolicy.Ask(dir: URL(fileURLWithPath: "/tmp/quilla-states"), kind: .audio, provider: "xai")
    func plan(_ work: MeetingWork.State, failed: Bool = false, transcript: Bool = true, refusal: String? = nil) -> Plan {
        ReaderNextStep.plan(work: work, failed: failed, transcript: transcript, summaryRefusal: refusal)
    }
    #expect(plan(.untranscribed(nil)).action == .transcribe(retry: false))
    #expect(plan(.untranscribed(nil), failed: true).action == .transcribe(retry: true))
    #expect(plan(.untranscribed(nil), transcript: false).action == .transcribe(retry: false))
    #expect(plan(.untranscribed(.consent(ask))).action == .confirm(ask))
    let local = MeetingPolicy.Ask(dir: ask.dir, kind: .audio, provider: "parakeet")
    let fresh = plan(.untranscribed(.consent(local)))
    #expect(!fresh.accepts(.confirm(ask)))
    #expect(!fresh.accepts(.transcribe(retry: false)))
    #expect(fresh.accepts(.confirm(local)))
    #expect(!plan(.recordOnly).accepts(.none))
    for refused in [MeetingWork.State.recordOnly, .interrupted, .unreadable, .untranscribed(.transcriptionOff),
                    .untranscribed(.missingAudio), .untranscribed(.engine(recorded: .xai))] {
        let shown = plan(refused, failed: true)
        #expect(shown.action == .none && shown.detail == MeetingWork.Refused(state: refused).errorDescription)
    }
    #expect(plan(.transcribed).action == .none && plan(.transcribed).detail.contains("no words"))
    #expect(plan(.transcribed, transcript: false, refusal: "Summaries are off in Settings.").detail == "Summaries are off in Settings.")
    #expect(plan(.transcribed, transcript: false).detail.contains("No summary was written"))

    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning")
    for track in ["mic.caf", "system.caf"] { try Data("synthetic".utf8).write(to: dir.appendingPathComponent(track)) }
    let url = dir.appendingPathComponent("meta.json")
    var meta = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    meta["files"] = ["mic": "mic.caf", "system": "system.caf"]
    try JSONSerialization.data(withJSONObject: meta).write(to: url)
    let unpinned = await ReaderNextStep.read(dir, failed: false, transcript: true)
    if TranscriptionPolicy.current == .recordOnly {
        #expect(unpinned.action == .none)
    } else {
        #expect(unpinned.action == .confirm(MeetingPolicy.Ask(dir: dir, kind: .audio, provider: TranscriptionPolicy.current.rawValue)))
    }
    let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    _ = await ReaderNextStep.read(dir, failed: true, transcript: false)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before)

    guard let destination = ProcessInfo.processInfo.environment["QUILL_RENDER_DIR"] else { return }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let library = MeetingLibrary(root: fixture.root)
    library.refresh()
    for _ in 0..<200 where library.selected?.id != dir || library.document == nil { try await Task.sleep(for: .milliseconds(25)) }
    library.failed.insert(dir.lastPathComponent)
    library.showTranscript = true
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    let view = NSHostingView(rootView: LibraryView(library: library))
    view.sizingOptions = []
    window.contentView = view
    window.orderFront(nil)
    defer { window.close() }
    for (name, dark, transcript) in [("state-untranscribed-light", false, true), ("state-no-summary-dark", true, false)] {
        library.showTranscript = transcript
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await Task.sleep(for: .milliseconds(600))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }
}
