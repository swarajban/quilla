import Foundation
import Synchronization

/// The only list of meetings the engine may finish without being asked again:
/// recordings this install started, and meetings the user explicitly sent for
/// processing. Launch recovery reads this list and never enumerates the
/// recordings folder, so an archive from another Mac or an older version is
/// opened without a provider call, an upload, a notes copy or a write.
///
/// Kept in the recordings root as `.quilla-work.json` and bound to this
/// install by an id in the app's preferences: a ledger that arrives inside a
/// copied archive authorizes nothing here. The file exists only while work is
/// outstanding, so a folder with nothing pending stays exactly as it was.
enum WorkLedger {
    enum Step: String, Codable, Sendable {
        /// Transcript, summary and notes mirror for one recording revision.
        case transcript
        /// Upload of the published meeting to the user's library.
        case sync
    }

    struct Entry: Codable, Equatable, Sendable {
        let folder: String
        /// The recording revision the transcript step was started for; nil for
        /// a meeting recorded before revisions existed.
        var revision: UUID?
        var steps: Set<Step>
    }

    private struct File: Codable {
        let install: UUID
        var entries: [Entry]
    }

    static let fileName = ".quilla-work.json"
    private static let maxBytes = 1 << 20
    private static let gate = Mutex(())

    static let install: UUID = {
        let key = "engineInstall"
        if let saved = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) { return saved }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }()

    static func file(in root: URL) -> URL {
        root.appendingPathComponent(fileName)
    }

    /// Outstanding work this install recorded in `root`. Reads one small file
    /// and nothing else.
    static func entries(in root: URL) -> [Entry] {
        gate.withLock { _ in load(root) }
    }

    static func entry(for dir: URL) -> Entry? {
        entries(in: dir.deletingLastPathComponent()).first { $0.folder == dir.lastPathComponent }
    }

    /// Record that `step` is outstanding for the meeting in `dir`. Starting the
    /// transcript step binds it to `revision`, replacing an earlier one.
    @discardableResult
    static func begin(_ step: Step, for dir: URL, revision: UUID? = nil) -> Bool {
        update(dir) { entry in
            var entry = entry ?? Entry(folder: dir.lastPathComponent, revision: nil, steps: [])
            if step == .transcript { entry.revision = revision }
            entry.steps.insert(step)
            return entry
        }
    }

    /// `step` is done, or can no longer happen, for the meeting in `dir`.
    @discardableResult
    static func finish(_ step: Step, for dir: URL) -> Bool {
        update(dir) { entry in
            guard var entry else { return nil }
            entry.steps.remove(step)
            return entry.steps.isEmpty ? nil : entry
        }
    }

    private static func update(_ dir: URL, _ change: (Entry?) -> Entry?) -> Bool {
        let root = dir.deletingLastPathComponent()
        let folder = dir.lastPathComponent
        return gate.withLock { _ in
            let before = load(root)
            var after = before.filter { $0.folder != folder }
            if let entry = change(before.first { $0.folder == folder }) { after.append(entry) }
            guard after != before else { return true }
            let url = file(in: root)
            do {
                if after.isEmpty {
                    try FileManager.default.removeItem(at: url)
                } else {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try encoder.encode(File(install: install, entries: after)).write(to: url, options: .atomic)
                }
                return true
            } catch {
                FileHandle.standardError.write(Data("couldn't update pending work in \(root.lastPathComponent)\n".utf8))
                return false
            }
        }
    }

    private static func load(_ root: URL) -> [Entry] {
        let url = file(in: root)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= maxBytes,
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data), file.install == install else { return [] }
        return file.entries.filter {
            !$0.folder.isEmpty && !$0.folder.hasPrefix(".") && !$0.folder.contains("/") && !$0.steps.isEmpty
        }
    }
}

extension LibrarySync.Tracking {
    /// Uploads this install started are retried after a relaunch.
    static let ledger = Self(
        pending: { WorkLedger.begin(.sync, for: $0) },
        settled: { WorkLedger.finish(.sync, for: $0) })
}
