import Foundation
import Security

/// The single Mac this app connects to. Non-secret fields live in UserDefaults,
/// the password lives in the Keychain.
struct HostSettings: Codable, Equatable {
    var hostname: String = ""
    var port: UInt16 = 5900
    var username: String = ""
    var savePassword: Bool = true

    private static let defaultsKey = "hostSettings"

    static func load() -> HostSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let settings = try? JSONDecoder().decode(HostSettings.self, from: data) else {
            return HostSettings()
        }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

enum PasswordStore {
    private static let service = "dev.personal.macremote"
    private static let account = "mac-password"

    static func load(account: String = Self.account) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Whether an item exists: `errSecItemNotFound` if not, and something else
    /// if the Keychain can't be read now.
    static func status(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result)
    }

    static func save(_ password: String, account: String = Self.account) {
        delete(account: account)
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: Data(password.utf8),
        ]
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func delete(account: String = Self.account) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
