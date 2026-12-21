import Foundation
@testable import quill

let summary = """
## Summary
We’re opening the east courtyard for a **three-night pilot** in June. The first run will pair a short film with a conversation, with space for 80 people under the plane trees.

## Decisions
- **Keep the screen low.** Use a freestanding frame on the brick wall side, leaving the garden entrance open.
- Start at dusk rather than a fixed time. Doors open 45 minutes before the screening.
- Reserve the first two rows for accessible seating and offer captions on all three nights.

## Next steps
- **Ari** will confirm projector availability and run a sound check on Thursday.
- **Lee** will bring two poster directions to the next review.
- **Jo** will check the rain plan with the gallery before tickets go live.
"""

let turns: [Transcript.Segment] = [
    .init(speaker: "me", start_ms: 9000, end_ms: 16200,
          text: "Can we walk through the courtyard setup? I want to keep a clear path from the gate to the garden."),
    .init(speaker: "Speaker 1", start_ms: 18600, end_ms: 28900,
          text: "We measured it yesterday. If the screen sits along the brick wall, we can fit eighty chairs and still have a wide aisle.", voice: 1),
    .init(speaker: "Speaker 2", start_ms: 31000, end_ms: 38900,
          text: "That also keeps the projector out of the tree canopy. I can check the sight lines on Thursday.", voice: 2),
    .init(speaker: "me", start_ms: 41000, end_ms: 46300,
          text: "Great. Let’s hold the first two rows for accessible seating. What about timing?"),
    .init(speaker: "Speaker 1", start_ms: 49000, end_ms: 55000,
          text: "I’d start at dusk and open the gates forty-five minutes before the film.", voice: 1)
]

struct Fixtures {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let now = Calendar.current.date(bySettingHour: 16, minute: 30, second: 0, of: Date())!

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func add(_ title: String, _ hours: Int = 0, _ minutes: Int = 34, meet: Bool = false) throws -> URL {
        let date = now.addingTimeInterval(-Double(hours) * 3600)
        let dir = root.appendingPathComponent(RecordingSession.folderBase(for: title, at: date), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let meta: [String: Any] = ["started": ISO8601DateFormatter().string(from: date),
                                   "duration_seconds": minutes * 60, "google_meet": meet]
        try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
        return dir
    }

    func save(_ segments: [Transcript.Segment], in dir: URL) throws {
        try Transcript(engine: "fixture", model: "fixture", created_at: "", segments: segments, meetTrackCount: 2)
            .write(to: dir)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}
