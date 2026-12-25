import Foundation

struct CaptureMarker: Codable, Equatable, Sendable {
    let revision: UUID
    let started: Date
    let leg: Int
    let meet: Bool
    struct Pins: Codable, Equatable, Sendable {
        let audio: String
        let text: String
    }
    var pins: Pins?

    var mic: String { leg == 0 ? "mic.caf" : "mic.r\(leg).caf" }
    var system: String { leg == 0 ? "system.caf" : "system.r\(leg).caf" }

    enum State: Equatable {
        case clear, interrupted(CaptureMarker), unreadable
    }

    static func file(in dir: URL) -> URL {
        dir.appendingPathComponent("capture.json")
    }

    static func state(in dir: URL) -> State {
        let url = file(in: dir)
        let info: URLResourceValues
        do {
            info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return .clear
        } catch {
            return .unreadable
        }
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= 4096,
              let data = try? Data(contentsOf: url), let marker = try? JSONDecoder().decode(Self.self, from: data),
              marker.leg >= 0, marker.started >= .distantPast, marker.started <= .distantFuture else { return .unreadable }
        if marker.pins == nil, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           json["pins"] != nil { return .unreadable }
        struct Commit: Decodable { let recordingRevision: UUID }
        if let meta = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
           let commit = try? JSONDecoder().decode(Commit.self, from: meta),
           commit.recordingRevision == marker.revision { return .clear }
        return .interrupted(marker)
    }

    func begin(in dir: URL) throws {
        guard Self.state(in: dir) == .clear else { throw CocoaError(.fileWriteFileExists) }
        try JSONEncoder().encode(self).write(to: Self.file(in: dir), options: .atomic)
    }

    mutating func pin(_ settings: Pins, in dir: URL) throws {
        guard Self.state(in: dir) == .interrupted(self), pins == nil else { throw CocoaError(.fileWriteFileExists) }
        var pinned = self
        pinned.pins = settings
        try JSONEncoder().encode(pinned).write(to: Self.file(in: dir), options: .atomic)
        self = pinned
    }

    func clear(in dir: URL) {
        let file = Self.file(in: dir)
        guard let data = try? Data(contentsOf: file),
              (try? JSONDecoder().decode(Self.self, from: data)) == self else { return }
        try? FileManager.default.removeItem(at: file)
    }
}
