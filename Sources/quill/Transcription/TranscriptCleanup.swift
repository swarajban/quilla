import Foundation

/// Tidies the segments of a freshly transcribed recording before they are
/// published. Pure and deterministic; never applied to a transcript that
/// already exists on disk, and it never removes or rewrites what was said.
enum TranscriptCleanup {
    /// Returns every segment, in order, with probable speaker bleed marked
    /// (`echo == true`), and how many were marked.
    static func apply(_ segments: [Transcript.Segment]) -> (segments: [Transcript.Segment], echoes: Int) {
        let marked = markingEcho(ordered(segments))
        return (marked, marked.filter { $0.echo == true }.count)
    }

    /// Start order, with every segment on the clock: no negative times and no
    /// segment that ends before it starts.
    static func ordered(_ segments: [Transcript.Segment]) -> [Transcript.Segment] {
        var indexed = [(index: Int, segment: Transcript.Segment)]()
        for (index, segment) in segments.enumerated() {
            let start = max(0, segment.start_ms)
            var fixed = segment
            if segment.start_ms != start || segment.end_ms < start {
                fixed = Transcript.Segment(speaker: segment.speaker, start_ms: start, end_ms: max(start, segment.end_ms),
                                           text: segment.text, voice: segment.voice, individual: segment.individual,
                                           echo: segment.echo)
            }
            indexed.append((index, fixed))
        }
        indexed.sort { a, b in
            a.segment.start_ms == b.segment.start_ms ? a.index < b.index : a.segment.start_ms < b.segment.start_ms
        }
        return indexed.map(\.segment)
    }

    // MARK: - Speaker bleed

    /// Slack when matching the two tracks' clocks.
    static let echoSlackMs = 1_000
    /// Shorter than this could be two people both saying "yes, sounds good".
    static let echoMinimumWords = 5
    /// Share of the microphone segment's words that must appear, in order, in
    /// what the other side was saying at that moment.
    static let echoShare = 0.8
    /// Share of the microphone segment's time the other side must have been
    /// speaking through. Repeating a sentence back afterwards is not an echo.
    static let echoOverlap = 0.5

    /// With the laptop's speakers on, the microphone hears the other side too
    /// and the transcript says everything twice, once as "me". A microphone
    /// segment is marked as an echo only when it is long enough to be no
    /// coincidence, the other track was speaking through most of it, and
    /// nearly all of it repeats those words in order. The segment stays in
    /// the transcript either way: the mark lets a reader dim or fold it, and
    /// a wrong mark costs nothing that was said.
    static func markingEcho(_ segments: [Transcript.Segment]) -> [Transcript.Segment] {
        let remote = segments.filter { $0.speaker != "me" }
        guard !remote.isEmpty else { return segments }
        return segments.map { segment in
            guard segment.speaker == "me", isEcho(segment, of: remote) else { return segment }
            var marked = segment
            marked.echo = true
            return marked
        }
    }

    static func isEcho(_ segment: Transcript.Segment, of remote: [Transcript.Segment]) -> Bool {
        let said = words(segment.text)
        guard said.count >= echoMinimumWords else { return false }
        let nearby = remote.filter {
            $0.start_ms <= segment.end_ms + echoSlackMs && $0.end_ms >= segment.start_ms - echoSlackMs
        }
        var covered = 0
        var reached = segment.start_ms
        for other in nearby {
            let from = max(reached, other.start_ms), to = min(segment.end_ms, other.end_ms)
            if to > from {
                covered += to - from
                reached = to
            }
        }
        let length = max(1, segment.end_ms - segment.start_ms)
        guard Double(covered) >= Double(length) * echoOverlap else { return false }
        let heard = nearby.flatMap { words($0.text) }
        return Double(commonInOrder(said, heard)) >= Double(said.count) * echoShare
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Length of the longest run of words both lists share in the same order.
    static func commonInOrder(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: b.count + 1)
        var current = previous
        for x in a {
            for (j, y) in b.enumerated() {
                current[j + 1] = x == y ? previous[j] + 1 : max(previous[j + 1], current[j])
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
