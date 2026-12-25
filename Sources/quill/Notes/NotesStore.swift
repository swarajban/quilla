import Foundation
import Observation

/// One meeting's notes while they are open in the notepad. Edits are saved to
/// notes.md shortly after typing stops (and at least every few seconds while
/// it continues) through a temp file and rename, so a crash never leaves a
/// torn file. Nothing is written until the user types, and a version of the
/// file changed by something else is set aside before it is replaced.
@MainActor @Observable
final class NotesStore {
    let dir: URL
    private(set) var notes = MeetingNotes()
    /// notes.md exists but is not a readable regular file; it is left alone.
    private(set) var unavailable = false
    private(set) var saveFailed = false
    /// The notes have outgrown what is saved; the last saved version stays.
    private(set) var tooLong = false
    /// When the meeting's timeline began, while it is being recorded. Lines
    /// started while this is set are stamped with the time since then.
    @ObservationIgnored var origin: Date?

    @ObservationIgnored private var known: Data?
    @ObservationIgnored private var dirtySince: Date?
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    static let pause: Duration = .milliseconds(800)
    static let longestUnsaved: TimeInterval = 5

    private final class Entry {
        weak var store: NotesStore?
        init(_ store: NotesStore) { self.store = store }
    }
    private static var open = [URL: Entry]()

    /// The single store for a meeting folder, shared by every view showing it.
    static func store(for dir: URL) -> NotesStore {
        let key = dir.standardizedFileURL
        if let store = open[key]?.store { return store }
        open = open.filter { $0.value.store != nil }
        let store = NotesStore(dir: dir)
        open[key] = Entry(store)
        return store
    }

    static func flushAll() {
        for entry in open.values { entry.store?.flush() }
    }

    init(dir: URL) {
        self.dir = dir
        reload()
    }

    /// Re-read notes.md unless there are edits waiting to be saved.
    func reload() {
        guard dirtySince == nil else { return }
        switch MeetingNotes.load(in: dir) {
        case .missing:
            (notes, known, unavailable) = (MeetingNotes(), nil, false)
        case .notes(let loaded, let data):
            guard data != known else { return }
            (notes, known, unavailable) = (loaded, data, false)
        case .unreadable:
            (notes, known, unavailable) = (MeetingNotes(), nil, true)
        }
    }

    func edit(_ text: String, now: Date = Date()) {
        guard !unavailable, text != notes.text else { return }
        notes.update(text: text, at: origin.map { max(0, Int(now.timeIntervalSince($0))) })
        pending?.cancel()
        if let dirtySince, now.timeIntervalSince(dirtySince) >= Self.longestUnsaved {
            flush()
            return
        }
        if dirtySince == nil { dirtySince = now }
        let deadline = ContinuousClock.now + Self.pause
        pending = Task {
            if ContinuousClock.now < deadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    /// Save now. Safe to call at any time; does nothing without edits.
    func flush() {
        pending?.cancel()
        pending = nil
        guard dirtySince != nil, !unavailable else { return }
        let url = dir.appendingPathComponent(MeetingNotes.fileName)
        let data = Data(notes.file.utf8)
        // Never write a file this app would then refuse to open again.
        tooLong = data.count > MeetingNotes.limit
        guard !tooLong else { return }
        do {
            switch MeetingNotes.load(in: dir) {
            case .unreadable:
                throw CocoaError(.fileWriteUnknown)
            case .missing:
                if data.isEmpty {
                    (known, dirtySince) = (nil, nil)
                    return
                }
            case .notes(let disk, let bytes):
                if bytes != known, bytes != data, !disk.isEmpty {
                    try Self.replace(dir.appendingPathComponent("notes.external-\(Self.stamp()).md"), with: bytes)
                }
            }
            try Self.replace(url, with: data)
            known = data
            dirtySince = nil
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }

    private static func stamp() -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        return format.string(from: Date())
    }

    /// Write beside the destination, push the bytes to disk, then rename over
    /// it: readers see the old file or the new one, never part of either.
    static func replace(_ url: URL, with data: Data) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        do {
            let handle = try FileHandle(forWritingTo: temp)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            guard rename(temp.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
}
