import Foundation

/// One thing someone agreed to do in a meeting, as its summary recorded it.
/// Derived for display only: from `insights.json` when the summary wrote one,
/// otherwise from the summary's own "Action items" or "Next steps" list.
/// Nothing is asked of a provider and nothing is written to produce these.
struct ActionItem: Equatable, Sendable, Identifiable, Codable {
    /// The meeting's folder name. Filled in by whoever knows the meeting.
    var folder = ""
    let text: String
    var owner: String?
    var mine = false
    /// When it is due, in the words used in the meeting ("Friday"), not a date.
    var due: String?
    var done = false

    var id: String { "\(folder)#\(key)" }

    var key: String {
        [text, owner ?? "", due ?? ""].map { value in
            let folded = Self.key(value)
            return folded.isEmpty ? value : folded
        }.joined(separator: "\u{1F}")
    }

    static func key(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return folded.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private enum CodingKeys: String, CodingKey { case text, owner, mine, due, done }

    /// The action items of the meeting in `dir`, given its current summary.
    static func read(in dir: URL, summary: String) -> [Self] {
        guard !summary.isEmpty else { return [] }
        let items: [Self]
        if let object = MeetingSidecar.object(MeetingSidecar.insights, in: dir),
           (object["version"] as? Int ?? 1) == 1,
           (object["recordingRevision"] as? String)?.lowercased() ==
               (MeetingSidecar.object("meta.json", in: dir)?["recordingRevision"] as? String)?.lowercased(),
           let listed = object["action_items"] as? [Any] {
            items = listed.compactMap { element in
                guard let entry = element as? [String: Any],
                      let text = (entry["text"] as? String).flatMap(MeetingTitle.cleanLine) else { return nil }
                let owner = (entry["owner"] as? String).flatMap(MeetingTitle.clean)
                return Self(text: text, owner: owner, mine: entry["mine"] as? Bool == true,
                            due: (entry["due"] as? String).flatMap(MeetingTitle.clean))
            }
        } else {
            items = parse(summary)
        }
        var seen = Set<String>()
        return items.filter { seen.insert($0.key).inserted }
    }

    private static let headings: Set<String> = ["action items", "actions", "next steps", "follow ups", "follow up", "to dos", "todo", "todos"]
    private static let me: Set<String> = ["you", "me", "i"]

    /// The top-level bullets under a summary's action heading. `- **Ari**:
    /// book the room (due Friday)` gives owner Ari and due Friday; a bullet
    /// that only opens with a bold name keeps its sentence and gets the owner.
    static func parse(_ markdown: String) -> [Self] {
        var result = [Self](), inside = false
        for raw in markdown.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                inside = headings.contains(key(line))
                continue
            }
            guard inside, raw.first == "-" || raw.first == "*", line.count > 2 else { continue }
            var body = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            var done = false
            for box in ["[ ]", "[x]", "[X]"] where body.hasPrefix(box) {
                done = box != "[ ]"
                body = String(body.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            }
            var owner: String?, due: String?
            if body.hasPrefix("**"), let close = body.range(of: "**", range: body.index(body.startIndex, offsetBy: 2)..<body.endIndex) {
                let name = body[body.index(body.startIndex, offsetBy: 2)..<close.lowerBound]
                    .trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces))
                let rest = body[close.upperBound...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, name.count <= 40, !rest.isEmpty {
                    owner = name
                    // "**Ari**: book the room" names the owner apart from the task; "**Ari** will book it" is a sentence.
                    body = rest.hasPrefix(":") ? String(rest.dropFirst()) : "\(name) \(rest)"
                }
            }
            if body.hasSuffix(")"), let open = body.range(of: "(due ", options: [.backwards, .caseInsensitive]) {
                due = String(body[open.upperBound...].dropLast()).trimmingCharacters(in: .whitespaces)
                body = String(body[..<open.lowerBound])
            }
            guard let text = MeetingTitle.cleanLine(LibraryPassage.plain(Substring(body))) else { continue }
            result.append(Self(text: text, owner: owner, mine: owner.map { me.contains($0.lowercased()) } ?? false,
                               due: due.flatMap(MeetingTitle.clean), done: done))
        }
        return result
    }
}
