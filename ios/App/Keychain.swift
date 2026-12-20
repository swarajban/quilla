import Foundation
import Security

enum Keychain: String {
    case library, xai
    enum Failure: Error { case inaccessible }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier!,
         kSecAttrAccount as String: rawValue]
    }

    static func connection() throws -> Connection? {
        guard let data = try library.read() else { return nil }
        return try JSONDecoder().decode(Connection.self, from: data)
    }

    static func transcriptionKey() throws -> XAIKey? {
        guard let data = try xai.read() else { return nil }
        guard let raw = String(data: data, encoding: .utf8),
              let key = XAIKey(raw, deviceToken: nil) else { throw Failure.inaccessible }
        return key
    }

    private func read() throws -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure.inaccessible }
        return data
    }

    static func save(_ connection: Connection) throws {
        try library.saveData(JSONEncoder().encode(connection))
    }

    static func save(_ key: XAIKey) throws {
        try xai.saveData(Data(key.value.utf8))
    }

    private func saveData(_ data: Data) throws {
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.inaccessible }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.inaccessible }
    }
}
