import CryptoKit
import Foundation
import Security

/// Secrets remain in the login keychain; preferences contain only routing aliases.
enum PairingStore {
    static var clientID: String {
        if let value = UserDefaults.standard.string(forKey: "clientIdentity") { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: "clientIdentity")
        return value
    }
    private static let service = "com.desklink.pairing.v1"
    static var receiverID: String {
        if let value = UserDefaults.standard.string(forKey: "receiverIdentity") { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: "receiverIdentity")
        return value
    }

    static func read(_ account: String) -> Data? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult static func save(_ data: Data, account: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
    }

    static func receiverSecret() throws -> Data {
        if let data = read("receiver"), data.count == 32 { return data }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess,
              save(Data(bytes), account: "receiver") else {
            throw NSError(domain: "DeskLink", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "The pairing couldn't be saved in Keychain. Unlock your keychain and try again."])
        }
        return Data(bytes)
    }

    static func key(for code: String) -> Data {
        Data(SHA256.hash(data: Data("DeskLink pairing v5:\(code)".utf8)))
    }

    static func clientSecret(for alias: String) -> Data? {
        guard let id = UserDefaults.standard.string(forKey: "pairedAlias.\(alias)") else { return nil }
        return read("client.\(id)")
    }

    /// Without reading the credential, which may also have been revoked on the other Mac.
    static func isPaired(with alias: String) -> Bool {
        UserDefaults.standard.string(forKey: "pairedAlias.\(alias)") != nil
    }

    /// The main Mac behind a saved name or address. Known only from sessions in which it
    /// proved the pairing; anything else stands for itself. Not a credential.
    static func identity(for alias: String, in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: "pairedAlias.\(alias)") ?? alias
    }

    /// Bonjour may announce a main Mac without its identity for a while. After a proven
    /// session its name is enough to find the saved pairing, which TLS still checks.
    static func rememberName(_ name: String, of receiverID: String, in defaults: UserDefaults = .standard) {
        defaults.set(receiverID, forKey: "pairedAlias.\(name)")
    }

    static func remember(secret: Data, receiverID: String, alias: String) -> Bool {
        guard secret.count == 32, save(secret, account: "client.\(receiverID)") else { return false }
        UserDefaults.standard.set(receiverID, forKey: "pairedAlias.\(alias)")
        UserDefaults.standard.set(receiverID, forKey: "pairedAlias.\(receiverID)")
        return true
    }

    static func forgetClients() { remove("receiver") }
    static func forgetReceivers() {
        for (key, value) in UserDefaults.standard.dictionaryRepresentation() where key.hasPrefix("pairedAlias.") {
            if let id = value as? String { remove("client.\(id)") }
            UserDefaults.standard.removeObject(forKey: key)
        }
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("wakeAddresses.") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
