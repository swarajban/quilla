import Foundation

/// One timed word, provider-agnostic. Both the local (parakeet) and cloud
/// (xAI) engines translate their own word structures into this before
/// segmentation, so the grouping rules live in exactly one place.
struct TimedWord: Sendable, Codable {
    let text: String
    var start: TimeInterval
    var end: TimeInterval
    var voice: String?

    func shifted(by base: Double) -> Self {
        Self(text: text, start: start + base, end: end + base, voice: voice)
    }
}

struct VoiceLabels {
    private var numbers: [String: Int] = [:]
    private let previous: Int

    init(previous: Int = 0) { self.previous = previous }

    mutating func number(for voice: String?) -> Int? {
        guard let voice else { return nil }
        if let n = numbers[voice] { return n }
        let n = previous + numbers.count + 1
        numbers[voice] = n
        return n
    }
}

/// Group word timings into readable segments: break on sentence-ending
/// punctuation, a silence gap, or a hard length cap so a run-on speaker still
/// wraps. Shared by every engine so transcript shape doesn't depend on which
/// provider produced the words.
enum Segmentizer {
    /// Titles that are followed by a name, never by a new sentence.
    static let titles: Set<String> = ["dr.", "mr.", "mrs.", "ms.", "prof.", "st.", "sr.", "jr.", "vs.", "no."]
    /// A pause this long after a full stop is a sentence break.
    static let sentencePause = 0.25

    /// Whether `word` closes a sentence, given the word that follows. A
    /// question or exclamation mark always does. A full stop does unless it
    /// belongs to a title ("Dr. Smith"), a number split by the recognizer
    /// ("$3." "5 million") or an abbreviation running on in lower case
    /// ("the U.S. office"). Closing quotes and brackets are looked through.
    static func endsSentence(_ word: TimedWord, before next: TimedWord?) -> Bool {
        let text = word.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’»)]"))
        if text.hasSuffix("?") || text.hasSuffix("!") { return true }
        guard text.hasSuffix(".") else { return false }
        guard let next, next.voice == word.voice else { return true }
        if titles.contains(text.lowercased()) { return false }
        if next.start - word.end >= sentencePause { return true }
        guard let first = next.text.first(where: { $0.isLetter || $0.isNumber }) else { return true }
        if first.isNumber { return !(text.dropLast().last?.isNumber ?? false) }
        return first.isUppercase
    }

    static func segments(from words: [TimedWord]) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        var current: [TimedWord] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            out.append(TranscriptSegment(
                start: first.start,
                end: last.end,
                text: current.map(\.text).joined(separator: " "),
                voice: first.voice
            ))
            current = []
        }

        for (index, word) in words.enumerated() {
            if let last = current.last, word.voice != last.voice || word.start - last.end > 1.0 {
                flush()
            }
            current.append(word)
            let next = index + 1 < words.count ? words[index + 1] : nil
            if endsSentence(word, before: next) || current.count >= 60 {
                flush()
            }
        }
        flush()
        return out
    }
}
