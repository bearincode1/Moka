import Foundation
import Security

/// Users Vault issued, kept until their lease ends so reconnects and restarts need no new one (as DataGrip does).
/// One item per Vault request (address + namespace + secret path): edited settings never reuse another role's user.
struct VaultCredentialCache: Sendable {
    var load: @Sendable (String) -> VaultCredentials?
    var save: @Sendable (String, VaultCredentials) -> Void
    var delete: @Sendable (String) -> Void

    /// A saved user is reused only while it has more than this left.
    static let margin: TimeInterval = 60

    static func key(_ s: VaultSettings, environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        func clean(_ t: String) -> String { t.trimmingCharacters(in: .whitespacesAndNewlines) }
        let given = clean(s.address)
        let address = clean(given.isEmpty ? environment["VAULT_ADDR"] ?? "" : given)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let secret = clean(s.secret).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(address)|\(clean(s.namespace))|\(secret)"
    }

    /// Keychain generic passwords, service "Moka.vault", account = the request key, value = JSON.
    static let keychain = VaultCredentialCache(
        load: { key in
            var q = query(key)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
                  let s = try? JSONDecoder().decode(Stored.self, from: d) else { return nil }
            return VaultCredentials(username: s.username, password: s.password, expires: Date(timeIntervalSince1970: s.expires))
        },
        save: { key, creds in
            guard let expires = creds.expires,
                  let data = try? JSONEncoder().encode(Stored(username: creds.username, password: creds.password,
                                                              expires: expires.timeIntervalSince1970)) else { return }
            let status = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var add = query(key)
                add[kSecValueData as String] = data
                SecItemAdd(add as CFDictionary, nil)
            }
        },
        delete: { key in SecItemDelete(query(key) as CFDictionary) }
    )

    private struct Stored: Codable { var username: String; var password: String; var expires: TimeInterval }

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Moka.vault",
         kSecAttrAccount as String: key]
    }
}
