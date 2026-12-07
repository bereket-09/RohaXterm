import Foundation
import Security

/// Credential vault backed by the macOS login Keychain.
///
/// Accounts are keyed by "user@host" (or "key:/path" for key passphrases), so a
/// password saved once is reused by every session, tab and jump host that
/// connects with the same login.
enum Vault {
    static let service = "TermDeck"

    static func password(for account: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func setPassword(_ password: String, for account: String) -> Bool {
        let data = Data(password.utf8)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
        if status == errSecSuccess {
            Activity.log(.admin, "vault-update", "Updated saved login \(account)", status: .info)
            return true
        }
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "RohaXterm: \(account)"
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let ok = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
            if ok { Activity.log(.admin, "vault-save", "Saved login \(account) to the vault", status: .info) }
            return ok
        }
        return false
    }

    static func delete(_ account: String) {
        if password(for: account) != nil {
            Activity.log(.admin, "vault-forget", "Removed saved login \(account)", status: .info)
        }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }

    /// All account names stored by TermDeck (no secrets are read).
    static func accounts() -> [String] {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }
}
