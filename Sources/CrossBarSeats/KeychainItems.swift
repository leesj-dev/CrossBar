import Foundation
import Security

/// The generic-password items of one Keychain service, one per account name. macOS lets only the app that
/// made an item open it, so the command line tool asks the app instead of reading these itself.
struct KeychainItems: PrivateItems {
    let service: String

    /// Reads attributes only, which needs no permission from the user.
    func notes() throws -> [String: Data] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw Self.failure(status) }
        var notes: [String: Data] = [:]
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let note = item[kSecAttrGeneric as String] as? Data else { continue }
            notes[account] = note
        }
        return notes
    }

    func load(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Self.failure(status) }
        return data
    }

    func save(_ data: Data, note: Data, account: String) throws {
        let values: [String: Any] = [kSecValueData as String: data, kSecAttrGeneric as String: note]
        let status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else {
            guard status == errSecSuccess else { throw Self.failure(status) }
            return
        }
        var item = query(account).merging(values) { _, new in new }
        item[kSecAttrLabel as String] = "CrossBar saved sign-in"
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.failure(added) }
    }

    func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure(status) }
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private static func failure(_ status: OSStatus) -> SeatError {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return SeatError("CrossBar couldn't use its saved sign-ins in the Keychain (\(reason)).")
    }
}
