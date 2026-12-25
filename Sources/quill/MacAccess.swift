import Foundation
import Security

protocol CredentialStore: Sendable {
    func read(_ id: UUID, for name: String) -> String?
    func add(_ value: String, id: UUID, for name: String) throws
    func remove(_ id: UUID, for name: String) throws
}

struct MacKeychain: CredentialStore {
    static let sandboxed = SecTaskCreateFromSelf(nil).map {
        SecTaskCopyValueForEntitlement($0, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
    } ?? false

    private func query(_ id: UUID, _ name: String) -> [CFString: Any] {
        var attributes: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "Quilla Mac · \(name)",
            kSecAttrAccount: id.uuidString
        ]
        if Self.sandboxed { attributes[kSecUseDataProtectionKeychain] = true }
        return attributes
    }

    func read(_ id: UUID, for name: String) -> String? {
        var query = query(id, name)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func add(_ value: String, id: UUID, for name: String) throws {
        var query = query(id, name)
        query[kSecValueData] = Data(value.utf8)
        if Self.sandboxed { query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw Failure() }
    }

    func remove(_ id: UUID, for name: String) throws {
        let status = SecItemDelete(query(id, name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure() }
    }

    private struct Failure: Error {}
}

enum Credential: String, CaseIterable {
    case xai, anthropic, device_token

    var group: String { self == .device_token ? "library" : "api_keys" }
    var variable: String { self == .device_token ? "QUILL_LIBRARY_TOKEN" : rawValue.uppercased() + "_API_KEY" }

    func accepts(_ value: String) -> Bool {
        let lower = value.lowercased()
        if lower.hasPrefix("xai-") { return self == .xai }
        if lower.hasPrefix("sk-ant-") { return self == .anthropic }
        return true
    }

    func override(in environment: [String: String]) -> String? {
        guard let value = environment[variable], self == .device_token || !value.isEmpty else { return nil }
        return value
    }

    func reference(in json: [String: Any]) -> UUID? {
        guard let id = (json["mac_keychain"] as? [String: Any])?[rawValue] as? String else { return nil }
        return UUID(uuidString: id)
    }

    func fileValue(in json: [String: Any]) -> String? {
        guard let value = (json[group] as? [String: Any])?[rawValue] as? String, !value.isEmpty else { return nil }
        return value
    }

    func resolve(in json: [String: Any], environment: [String: String], store: any CredentialStore) -> String? {
        if let override = override(in: environment) { return override }
        if let file = fileValue(in: json) { return file }
        guard let id = reference(in: json) else { return nil }
        return store.read(id, for: rawValue)
    }
}

struct FolderAccess {
    let recordings: URL?
    let notes: URL?
    let recordingsUnavailable: Bool
    let notesUnavailable: Bool
    let stale: Bool
    private let grants: [String: (path: String, bookmark: String)]
    var failed: Bool { recordingsUnavailable || notesUnavailable }

    func matches(_ json: [String: Any]) -> Bool {
        let bookmarks = json["mac_bookmarks"] as? [String: Any]
        return grants.allSatisfy { key, grant in
            json[key] as? String == grant.path && bookmarks?[key] as? String == grant.bookmark
        }
    }

    var guidance: String? {
        if recordingsUnavailable {
            return "Read-only. Choose the recordings folder again in Settings → Recording, then restart Quilla."
        }
        if notesUnavailable {
            return "Notes mirroring paused. Choose the notes folder again in Settings → Recording, then restart Quilla."
        }
        // A stale bookmark still opened its folder; launch renews it quietly.
        return nil
    }

    static func bookmark(_ url: URL) throws -> String {
        try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil,
                             relativeTo: nil).base64EncodedString()
    }

    init(json: [String: Any], resolve: (Data, inout Bool) throws -> URL = Self.resolve) {
        var stale = false
        var grants: [String: (path: String, bookmark: String)] = [:]
        func folder(_ key: String) -> (URL?, Bool) {
            guard let path = json[key] as? String, !path.isEmpty else { return (nil, false) }
            var outdated = false
            guard let encoded = (json["mac_bookmarks"] as? [String: Any])?[key] as? String,
                  let data = Data(base64Encoded: encoded),
                  let url = try? resolve(data, &outdated) else { return (nil, true) }
            stale = stale || outdated
            grants[key] = (path, encoded)
            return (url, false)
        }
        (recordings, recordingsUnavailable) = folder("recordings_dir")
        (notes, notesUnavailable) = folder("notes_dir")
        self.stale = stale
        self.grants = grants
    }

    private static func resolve(_ data: Data, _ stale: inout Bool) throws -> URL {
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            url.stopAccessingSecurityScopedResource()
            throw CocoaError(.fileWriteNoPermission)
        }
        return url
    }
}
