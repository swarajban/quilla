import Foundation

/// Local lexical retrieval for Ask: nothing here touches the network. Turns
/// are grouped into short passages, indexed once, and ranked with BM25.
enum AskText {
    static let stopwords: Set<String> = [
        "a", "about", "across", "after", "all", "also", "am", "an", "and", "any", "are", "as", "at", "be", "been", "but", "by",
        "can", "could", "did", "do", "doe", "for", "from", "had", "has", "have", "he", "her", "him", "his", "how", "i",
        "if", "in", "into", "is", "it", "its", "just", "me", "my", "no", "not", "of", "on", "or", "our", "say", "said",
        "she", "so", "some", "than", "that", "the", "their", "them", "then", "there", "these", "they", "thi", "this",
        "to", "up", "us", "wa", "was", "we", "were", "what", "when", "where", "which", "who", "why", "will", "with",
        "would", "you", "your", "meeting", "tell", "give", "please",
    ]

    /// Lowercased, accent-folded, lightly stemmed words with stopwords removed.
    /// Works on bytes: a library's worth of transcripts goes through here
    /// before the first library question is answered.
    static func tokens(_ text: String) -> [String] {
        var out = [String]()
        var word = [UInt8]()
        word.reserveCapacity(32)
        var ascii = true
        func flush() {
            guard !word.isEmpty else { return }
            defer {
                word.removeAll(keepingCapacity: true)
                ascii = true
            }
            if !ascii {
                let folded = String(decoding: word, as: UTF8.self).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                word = Array(folded.utf8)
            }
            stem(&word)
            guard word.count > 1 || (48...57).contains(word[0]) else { return }
            let token = String(decoding: word, as: UTF8.self)
            if !stopwords.contains(token) { out.append(token) }
        }
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 128 {
                if (97...122).contains(value) || (48...57).contains(value) {
                    word.append(UInt8(value))
                } else if (65...90).contains(value) {
                    word.append(UInt8(value + 32))
                } else {
                    flush()
                }
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                word.append(contentsOf: String(scalar).utf8)
                ascii = false
            } else {
                flush()
            }
        }
        flush()
        return out
    }

    /// The question's content words as prefixes ("decided" and "decisions"
    /// both become "deci..."-style stems), for a full-text index to match.
    static func keywords(_ text: String, limit: Int = 16) -> String {
        var seen = Set<String>()
        return tokens(text).map { $0.utf8.count > 3 && $0.hasSuffix("y") ? String($0.dropLast()) : $0 }
            .filter { seen.insert($0).inserted }.prefix(limit).joined(separator: " ")
    }

    private static let endings: [(suffix: [UInt8], longer: Int, drop: Int, add: [UInt8])] = [
        (Array("ing".utf8), 5, 3, []), (Array("ion".utf8), 5, 3, []), (Array("ions".utf8), 6, 4, []),
        (Array("ies".utf8), 4, 3, Array("y".utf8)), (Array("ed".utf8), 4, 2, []), (Array("es".utf8), 3, 2, []),
    ]

    /// Enough stemming that "decisions" finds "decided" and "items" finds "item".
    static func stem(_ word: inout [UInt8]) {
        let count = word.count
        for ending in endings where count > ending.longer && word.suffix(ending.suffix.count).elementsEqual(ending.suffix) {
            word.removeLast(ending.drop)
            word += ending.add
            return
        }
        guard let last = word.last else { return }
        if count > 3, last == 115, word[count - 2] != 115 {
            word.removeLast()
        } else if count > 4, last == 101 {
            word.removeLast()
        }
    }
}

struct AskIndex: Sendable {
    struct Passage: Equatable, Sendable {
        let meeting: Int
        /// Turn indices in the meeting; empty for the meeting's summary.
        let turns: Range<Int>
        let length: Int
    }

    struct Hit: Equatable, Sendable {
        let passage: Int
        let score: Double
    }

    private(set) var passages = [Passage]()
    private var postings = [String: [(passage: Int32, count: Int32)]]()
    private var total = 0

    /// Passages of about `size` characters; a meeting's summary is one more
    /// passage, so a question can land on it as well as on what was said.
    init(_ meetings: [AskMaterial], size: Int = 700) {
        for (index, meeting) in meetings.enumerated() {
            let title = AskText.tokens(meeting.title)
            if !meeting.summary.isEmpty || !meeting.notes.isEmpty {
                add(Passage(meeting: index, turns: 0..<0, length: 0),
                    tokens: title + AskText.tokens(meeting.summary) + AskText.tokens(meeting.notes))
            }
            var start = 0, characters = 0
            var tokens = [String]()
            for (turn, entry) in meeting.turns.enumerated() {
                tokens += AskText.tokens(entry.text)
                tokens += AskText.tokens(entry.speaker)
                characters += entry.text.utf8.count
                if characters >= size || turn - start >= 7 || turn == meeting.turns.count - 1 {
                    add(Passage(meeting: index, turns: start..<turn + 1, length: 0), tokens: tokens)
                    start = turn + 1
                    characters = 0
                    tokens.removeAll(keepingCapacity: true)
                }
            }
        }
    }

    private mutating func add(_ passage: Passage, tokens: [String]) {
        guard !tokens.isEmpty else { return }
        let id = Int32(passages.count)
        passages.append(Passage(meeting: passage.meeting, turns: passage.turns, length: tokens.count))
        total += tokens.count
        var counts = [String: Int32]()
        for token in tokens { counts[token, default: 0] += 1 }
        for (token, count) in counts { postings[token, default: []].append((id, count)) }
    }

    /// BM25 over the passages, best first. Ties keep the earlier passage, so
    /// results are stable from run to run.
    func search(_ query: String, limit: Int = 200) -> [Hit] {
        let terms = Set(AskText.tokens(query))
        guard !terms.isEmpty, !passages.isEmpty else { return [] }
        let average = Double(total) / Double(passages.count)
        var scores = [Int32: Double]()
        for term in terms {
            guard let list = postings[term] else { continue }
            let rarity = log(1 + (Double(passages.count) - Double(list.count) + 0.5) / (Double(list.count) + 0.5))
            for (id, count) in list {
                let frequency = Double(count)
                let length = Double(passages[Int(id)].length)
                scores[id, default: 0] += rarity * frequency * 2.2 / (frequency + 1.2 * (0.25 + 0.75 * length / average))
            }
        }
        var hits = [Hit]()
        hits.reserveCapacity(scores.count)
        for (id, score) in scores { hits.append(Hit(passage: Int(id), score: score)) }
        hits.sort { $0.score == $1.score ? $0.passage < $1.passage : $0.score > $1.score }
        return Array(hits.prefix(limit))
    }
}

/// A plain-language time window in a question ("this week", "yesterday"),
/// so library questions about recent meetings look at recent meetings.
enum AskWindow {
    static func range(in question: String, now: Date, calendar: Calendar = .current) -> Range<Date>? {
        let text = " " + question.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ") + " "
        let today = calendar.startOfDay(for: now)
        func days(_ back: Int, _ length: Int) -> Range<Date>? {
            guard let start = calendar.date(byAdding: .day, value: -back, to: today),
                  let end = calendar.date(byAdding: .day, value: length, to: start) else { return nil }
            return start..<end
        }
        if text.contains(" today ") { return days(0, 1) }
        if text.contains(" yesterday ") { return days(1, 1) }
        if let week = calendar.dateInterval(of: .weekOfYear, for: now) {
            if text.contains(" this week ") { return week.start..<week.end }
            if text.contains(" last week "), let start = calendar.date(byAdding: .day, value: -7, to: week.start) {
                return start..<week.start
            }
        }
        if let month = calendar.dateInterval(of: .month, for: now) {
            if text.contains(" this month ") { return month.start..<month.end }
            if text.contains(" last month "), let start = calendar.date(byAdding: .month, value: -1, to: month.start) {
                return start..<month.start
            }
        }
        if text.contains(" recent ") || text.contains(" recently ") || text.contains(" lately ") { return days(14, 15) }
        return nil
    }
}
