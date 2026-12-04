import Foundation
import Security

nonisolated enum KeychainStore {
    private static let service = "com.mayuecho.apiKeys"

    static func save(_ value: String, forAccount account: String) {
        guard let data = value.data(using: .utf8) else {
            return
        }

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        // Update in place rather than delete-then-add, so a failed write (a locked keychain,
        // say) never leaves the connection without its old key.
        let status = SecItemUpdate(baseQuery(for: account) as CFDictionary, attributes as CFDictionary)

        guard status == errSecItemNotFound else {
            return
        }

        let query = baseQuery(for: account).merging(attributes) { _, new in new }
        SecItemAdd(query as CFDictionary, nil)
    }

    static func read(forAccount account: String) -> String? {
        var query = baseQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }

        return value
    }

    static func delete(forAccount account: String) {
        SecItemDelete(baseQuery(for: account) as CFDictionary)
    }

    private static func baseQuery(for account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
