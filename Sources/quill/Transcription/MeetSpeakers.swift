import Foundation

struct MeetSpeakers {
    let original: Transcript
    let groups: [Group]
    var names: [Int: String] = [:]
    var exceptions: [Int: String] = [:]

    struct Group: Identifiable {
        let id: Int
        let turns: [Int]
    }

    init(_ transcript: Transcript) {
        original = transcript
        let remote = transcript.segments.indices.filter { transcript.segments[$0].speaker != "me" }
        let grouped = Dictionary(grouping: remote) { transcript.segments[$0].voice ?? 0 }
        groups = grouped.map { Group(id: $0.key, turns: $0.value) }
            .sorted { ($0.id == 0 ? Int.max : $0.id) < ($1.id == 0 ? Int.max : $1.id) }
        for i in remote {
            let segment = transcript.segments[i]
            let name = segment.speaker == Transcript.remote(segment.voice) ? "" : segment.speaker
            if let voice = segment.voice, segment.individual != true {
                names[voice] = name
            } else {
                exceptions[i] = name
            }
        }
    }

    static func valid(_ name: String) -> Bool {
        name.count <= 64 && name.contains(where: \.isLetter)
            && !["me", "them", "remote", "unknown", "unknown speaker", "anonymous"].contains(name.lowercased())
            && !name.lowercased().hasPrefix("speaker ")
            && name.allSatisfy { $0.isLetter || $0.isNumber || " .-’'·".contains($0) }
    }

    func edited() throws -> Transcript {
        var transcript = original
        for group in groups {
            for i in group.turns {
                let input = exceptions[i] ?? names[group.id] ?? ""
                let name = input.trimmingCharacters(in: .whitespaces)
                guard name.isEmpty || Self.valid(name) else { throw EditError.invalidName }
                let voice = original.segments[i].voice
                transcript.segments[i].speaker = name.isEmpty ? Transcript.remote(voice) : name
                transcript.segments[i].individual = voice != nil && exceptions[i] != nil ? true : nil
            }
        }
        return transcript
    }

    enum EditError: LocalizedError {
        case invalidName, stale
        var errorDescription: String? {
            switch self {
            case .invalidName:
                "Use a name up to 64 characters (letters, numbers, spaces, periods, apostrophes or hyphens). Clear it to stay anonymous."
            case .stale:
                "The recording changed. Reopen its finished transcript before editing."
            }
        }
    }
}

extension LibrarySync {
    func saveMeetSpeakers(_ edits: MeetSpeakers, in dir: URL) throws {
        let meta = try SessionMeta.read(from: dir)
        guard CaptureMarker.state(in: dir) == .clear, meta.meet, edits.original.meetTrackCount == meta.tracks.count,
              edits.original.recordingRevision == meta.revision,
              try Transcript.read(dir) == edits.original else { throw MeetSpeakers.EditError.stale }
        var updated = try edits.edited()
        guard updated != edits.original else { return }
        if updated.originalWrite == nil {
            updated.originalWrite = try dir.appendingPathComponent("transcript.json")
                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        prepare(dir)
        try updated.write(to: dir)
        enqueue(dir)
    }
}

enum MeetTranscript {
    enum Target: Hashable {
        case voice(Int)
        case turn(Int)
    }

    struct Suggestion: Equatable {
        let name: String
        let turn: Int
    }

    private struct Entry {
        let name: String
        let text: String
        let seconds: Int
        var window: Int
    }

    private static func entries(_ export: String) -> [Entry] {
        var entries: [Entry] = []
        var time: Int?
        var block = 0
        for raw in export.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(["\u{FEFF}"]))
            var inline = false
            if let stamp = line.prefixMatch(of: /^\[?([0-9]{1,2}):([0-5][0-9]):([0-5][0-9])\]?(?:\s+|$)/) {
                let seconds = Int(stamp.1)! * 3600 + Int(stamp.2)! * 60 + Int(stamp.3)!
                if let time {
                    guard seconds >= time else { return [] }
                    for i in block..<entries.count {
                        entries[i].window = min(entries[i].window, seconds - time)
                    }
                }
                block = entries.count
                time = seconds
                line.removeSubrange(stamp.range)
                inline = !line.isEmpty
            }
            guard let time, let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let text = String(line[line.index(after: colon)...])
            entries.append(Entry(name: name, text: text, seconds: time, window: inline ? 0 : 300))
        }
        return entries
    }

    private static func phrases(_ text: String) -> [String] {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard words.count >= 6 else { return [] }
        return (0...(words.count - 6)).compactMap { start in
            let phrase = words[start..<(start + 6)]
            return Set(phrase).count >= 5 ? phrase.joined(separator: " ") : nil
        }
    }

    static func suggestions(export: String, for transcript: Transcript) -> [Target: Suggestion] {
        let entries = entries(export)
        guard entries.count >= 2 else { return [:] }
        var index: [String: Int] = [:]
        for (i, entry) in entries.enumerated() {
            for phrase in phrases(entry.text) {
                index[phrase] = index[phrase] == nil ? i : -1
            }
        }
        let turns = transcript.segments.map { phrases($0.text) }
        var seen = Set<String>(), repeated = Set<String>()
        for phrase in turns.joined() where !seen.insert(phrase).inserted { repeated.insert(phrase) }

        var result: [Target: Suggestion] = [:]
        var conflicts = Set<Target>()
        var localNames = Set<String>()
        let mic = transcript.segments.filter { $0.speaker == "me" }
        var anchors = Set<Int>()
        var last = -1
        var earliest = Int.min, latest = Int.max
        for (i, phrases) in turns.enumerated() {
            let matches = Set(phrases.compactMap { repeated.contains($0) ? nil : index[$0] })
                .subtracting([-1])
            guard !matches.isEmpty else { continue }
            guard matches.count == 1, let match = matches.first, match >= last else { return [:] }
            last = match
            let entry = entries[match]
            let segment = transcript.segments[i]
            let offset = segment.start_ms / 1000 - entry.seconds
            earliest = max(earliest, offset - entry.window - 5)
            latest = min(latest, offset + 5)
            guard earliest <= latest else { return [:] }
            anchors.insert(match)
            if segment.speaker == "me" {
                localNames.insert(entry.name.lowercased())
                continue
            }
            guard !mic.contains(where: { $0.start_ms < segment.end_ms && $0.end_ms > segment.start_ms })
            else { continue }
            let key = segment.individual == true ? .turn(i) : segment.voice.map(Target.voice) ?? .turn(i)
            guard MeetSpeakers.valid(entry.name), result[key] == nil || result[key]?.name == entry.name
            else { conflicts.insert(key); continue }
            result[key] = Suggestion(name: entry.name, turn: i)
        }
        guard anchors.count >= 2 else { return [:] }
        return result.filter { !conflicts.contains($0.key) && !localNames.contains($0.value.name.lowercased()) }
    }
}
