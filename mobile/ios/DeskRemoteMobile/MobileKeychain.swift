import DeskCore
import Foundation
import Security

/// Server URL, personal controller key and account label of the signed-in user.
struct MobileCredentials: Codable, Equatable, Sendable {
    let server: String
    let key: String
    let account: String
}

/// The controller key is a bearer secret, so it lives in the Keychain (this device only, after first unlock)
/// rather than in UserDefaults.
enum MobileKeychain {
    private static let service = "com.deskremote.mobile"
    private static let account = "controller"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func load() -> MobileCredentials? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(MobileCredentials.self, from: data)
    }

    static func save(_ credentials: MobileCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        SecItemDelete(baseQuery as CFDictionary)
        var item = baseQuery
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw DeskError.response("无法将登录凭据保存到钥匙串（\(status)）。")
        }
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}
