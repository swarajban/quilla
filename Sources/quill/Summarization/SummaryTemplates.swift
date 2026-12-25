import Foundation

/// The templates a person can choose from: the built-in ones plus their own,
/// which are plain files in a folder next to the settings file.
///
/// A template file is Markdown or text. An optional first line `# Name` names
/// it and an optional `> one line` after that describes it; the rest says which
/// sections to write, in the person's own words. The grounding rules, the
/// title line and the action item format are added around it, so a custom
/// template keeps titles and action items working. A file named like a
/// built-in template (`general.md`) replaces it.
enum SummaryTemplates {
    static let folder = Config.path.deletingLastPathComponent().appendingPathComponent("templates", isDirectory: true)
    static let defaultKey = "summaryTemplate"
    /// Per-meeting choices: `{"template": "standup"}` beside the recording.
    static let optionsFile = "summary.options.json"

    /// Built-in templates with the person's own merged in, in a stable order.
    static func all(in folder: URL = folder) -> [SummaryTemplate] {
        var templates = SummaryTemplate.builtIn
        for custom in custom(in: folder) {
            if let index = templates.firstIndex(where: { $0.id == custom.id }) {
                templates[index] = custom
            } else {
                templates.append(custom)
            }
        }
        return templates
    }

    private static let listed = Locked<[SummaryTemplate]?>(nil)

    /// The templates for a picker that must not wait on the disk: what was
    /// listed last time (the built-in ones the first time), refreshed in the
    /// background on every call.
    static func picker() -> [(id: String, name: String)] {
        let known = listed.withLock { $0 } ?? SummaryTemplate.builtIn
        Task.detached(priority: .utility) {
            let fresh = all()
            listed.withLock { $0 = fresh }
        }
        return known.map { ($0.id, $0.name) }
    }

    static func template(_ id: String?, in folder: URL = folder) -> SummaryTemplate? {
        guard let id, !id.isEmpty else { return nil }
        return all(in: folder).first { $0.id == id }
    }

    /// The person's own templates, sorted by name. Unreadable, empty and
    /// oversized files are skipped.
    static func custom(in folder: URL = folder) -> [SummaryTemplate] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        var found = [String: SummaryTemplate]()
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where ["md", "markdown", "txt"].contains(file.pathExtension.lowercased()) {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize, size > 0, size <= 32_768,
                  let text = try? String(contentsOf: file, encoding: .utf8),
                  let template = parse(text, file: file.deletingPathExtension().lastPathComponent),
                  found[template.id] == nil else { continue }
            found[template.id] = template
        }
        return found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// One template from the text of its file.
    static func parse(_ text: String, file: String) -> SummaryTemplate? {
        let id = String(file.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
            .split(separator: "-").joined(separator: "-")
        guard !id.isEmpty, id.count <= 60 else { return nil }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)[...]
        func skipBlank() { while lines.first?.allSatisfy(\.isWhitespace) == true { lines.removeFirst() } }
        skipBlank()
        var name = file.trimmingCharacters(in: .whitespaces)
        if let first = lines.first, first.hasPrefix("# ") {
            let title = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { name = String(title.prefix(60)) }
            lines.removeFirst()
            skipBlank()
        }
        var detail = "Your template"
        if let first = lines.first, first.hasPrefix("> ") {
            let line = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { detail = String(line.prefix(120)) }
            lines.removeFirst()
        }
        let sections = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sections.isEmpty else { return nil }
        return SummaryTemplate(id: id, name: name, detail: detail, sections: sections)
    }

    static let starter = """
    # My template
    > One line that describes it in menus

    ## Summary
    Two sentences at most: what this meeting was about and what came out of it.

    ## Highlights
    The three to five points that matter most, one bullet each.

    ## Action items
    One bullet for each commitment, in the action item format.

    """

    /// Write a starter template the person can edit, never over a file that
    /// is already there, and return where it is.
    static func createStarter(in folder: URL = folder) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var file = folder.appendingPathComponent("my-template.md")
        var count = 2
        while FileManager.default.fileExists(atPath: file.path) {
            file = folder.appendingPathComponent("my-template-\(count).md")
            count += 1
        }
        try Data(starter.utf8).write(to: file, options: .withoutOverwriting)
        return file
    }

    /// The template new meetings use unless one is chosen for the meeting.
    static func defaultID(_ defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: defaultKey) ?? SummaryTemplate.general.id
    }

    static func setDefault(_ id: String?, _ defaults: UserDefaults = .standard) {
        if let id, id != SummaryTemplate.general.id {
            defaults.set(id, forKey: defaultKey)
        } else {
            defaults.removeObject(forKey: defaultKey)
        }
    }

    /// The template chosen for one meeting, if any was.
    static func choice(in dir: URL) -> String? {
        let url = dir.appendingPathComponent(optionsFile)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= 4_096,
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["template"] as? String
    }

    /// Remember the template the person picked for this meeting, when they
    /// start it or when they regenerate its summary. Nil forgets the choice.
    static func remember(_ id: String?, in dir: URL) {
        let url = dir.appendingPathComponent(optionsFile)
        guard let id, !id.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONSerialization.data(withJSONObject: ["template": id], options: [.sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// The template a meeting's summary should use: the one chosen for it,
    /// else the person's default, else the general one. A choice that no
    /// longer exists (a deleted file) falls through rather than failing.
    static func resolve(for dir: URL, in folder: URL = folder, defaults: UserDefaults = .standard) -> SummaryTemplate {
        template(choice(in: dir), in: folder) ?? template(defaultID(defaults), in: folder) ?? .general
    }
}
