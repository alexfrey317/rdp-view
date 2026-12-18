import Foundation
import Security

struct Login: Codable {
    var host = ""
    var domain = ""
    var username = ""
    var password = ""

    var valid: Bool { !host.isEmpty && !username.isEmpty && !password.isEmpty }
}

enum LoginStore {
    private static func query(_ account: String = "login") -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.alexfrey317.rdpview",
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) throws -> Data? {
        var item = query(account)
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw CocoaError(.fileReadNoPermission)
        }
        return data
    }

    static func load() throws -> Login? {
        if let data = try read("login") {
            let login = try JSONDecoder().decode(Login.self, from: data)
            try? removeLegacy()
            return login
        }
        let defaults = UserDefaults.standard
        guard let username = defaults.string(forKey: "rdp_username") else { return nil }
        guard let data = try read("rdp-password"),
              let password = String(data: data, encoding: .utf8) else {
            try removeLegacy()
            return nil
        }
        let login = Login(host: defaults.string(forKey: "rdp_host") ?? "",
                          domain: defaults.string(forKey: "rdp_domain") ?? "",
                          username: username, password: password)
        guard login.valid else {
            try removeLegacy()
            return nil
        }
        try save(login)
        return login
    }

    static func save(_ login: Login) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(login),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query() as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query().merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
        try? removeLegacy()
    }

    private static func removeLegacy() throws {
        for key in ["rdp_username", "rdp_domain", "rdp_host"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try delete("rdp-password")
    }

    private static func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    static func forget() throws {
        try removeLegacy()
        try delete("login")
    }
}
