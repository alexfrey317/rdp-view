import Foundation
import Security

struct Login: Codable {
    var host = ""
    var domain = ""
    var username = ""
    var password = ""

    var valid: Bool { !host.isEmpty && !username.isEmpty && !password.isEmpty }
}

struct VpnSettings: Codable, Equatable {
    var enabled = false
    var gatewayURL = ""
    var username = ""

    var normalizedGateway: String {
        let trimmed = gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let schemeEnd = trimmed.range(of: "://") {
            let prefix = trimmed[..<schemeEnd.lowerBound]
            if prefix.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) == nil {
                return trimmed
            }
        }
        return "https://\(trimmed)"
    }

    var canonicalGateway: String {
        VpnCookieCache.canonicalGatewayKey(normalizedGateway)
    }

    var displayHost: String {
        URL(string: normalizedGateway)?.host ?? normalizedGateway
    }

    var valid: Bool {
        guard enabled else { return true }
        guard let url = URL(string: normalizedGateway),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return true
    }
}

enum VpnCookieCache {
    struct CachedSession: Equatable {
        let gatewayURL: String
        let cookie: String
    }

    private static let account = "vpn-cookie"
    private static let warmAge: TimeInterval = 25 * 60
    private static let maxAge: TimeInterval = 8 * 60 * 60

    private struct Entry: Codable {
        let gatewayURL: String
        let username: String?
        let resolvedGatewayURL: String?
        let cookie: String
        let savedAt: Date
    }

    /// Lowercases scheme and host only while preserving case-sensitive gateway paths and queries.
    static func canonicalGatewayKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed) else { return trimmed }
        comps.scheme = comps.scheme?.lowercased()
        comps.host = comps.host?.lowercased()
        if comps.scheme == "https" && comps.port == 443 {
            comps.port = nil
        }
        if comps.path.isEmpty {
            comps.path = "/"
        }
        comps.fragment = nil
        return comps.string ?? trimmed
    }

    static func load(forGateway gatewayURL: String, username: String, includeLocked: Bool = false) -> CachedSession? {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantedKey = canonicalGatewayKey(gatewayURL)
        guard let data = try? LoginStore.readRaw(account),
              let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
            return nil
        }
        let savedUser = (entry.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard canonicalGatewayKey(entry.gatewayURL) == wantedKey,
              savedUser == cleanUser,
              (0..<(includeLocked ? maxAge : warmAge)).contains(Date().timeIntervalSince(entry.savedAt)),
              !entry.cookie.isEmpty else {
            return nil
        }
        let targetGateway = (entry.resolvedGatewayURL?.isEmpty == false)
            ? entry.resolvedGatewayURL!
            : entry.gatewayURL
        return CachedSession(gatewayURL: targetGateway, cookie: entry.cookie)
    }

    /// Loads any stored session cookie regardless of local reuse `maxAge`, so sign-out still
    /// attempts gateway revocation for sessions past the reuse window.
    static func loadAnyForLogout() -> CachedSession? {
        guard let data = try? LoginStore.readRaw(account),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              !entry.cookie.isEmpty else {
            return nil
        }
        let targetGateway = (entry.resolvedGatewayURL?.isEmpty == false)
            ? entry.resolvedGatewayURL!
            : entry.gatewayURL
        return CachedSession(gatewayURL: targetGateway, cookie: entry.cookie)
    }

    static func hasWarmSession(forGateway gatewayURL: String, username: String) -> Bool {
        load(forGateway: gatewayURL, username: username) != nil
    }

    static func save(
        forGateway gatewayURL: String,
        username: String,
        resolvedGateway: String? = nil,
        cookie: String
    ) {
        let key = canonicalGatewayKey(gatewayURL)
        let resolved = (resolvedGateway?.isEmpty == false) ? resolvedGateway : gatewayURL
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let entry = Entry(
            gatewayURL: key,
            username: cleanUser,
            resolvedGatewayURL: resolved,
            cookie: cookie,
            savedAt: Date()
        )
        if let data = try? JSONEncoder().encode(entry) {
            try? LoginStore.writeRaw(account, data: data)
        }
    }

    static func clear() {
        try? LoginStore.deleteRaw(account)
    }
}

enum LoginStore {
    private static func query(_ account: String = "login") -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.alexfrey317.rdpview",
         kSecAttrAccount as String: account]
    }

    fileprivate static func readRaw(_ account: String) throws -> Data? {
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

    fileprivate static func writeRaw(_ account: String, data: Data) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query(account).merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
    }

    fileprivate static func deleteRaw(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    static func load() throws -> Login? {
        if let data = try readRaw("login") {
            let login = try JSONDecoder().decode(Login.self, from: data)
            try? removeLegacy()
            return login
        }
        let defaults = UserDefaults.standard
        guard let username = defaults.string(forKey: "rdp_username") else { return nil }
        guard let data = try readRaw("rdp-password"),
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
        try writeRaw("login", data: try JSONEncoder().encode(login))
        try? removeLegacy()
    }

    static func loadVpnSettings() -> VpnSettings {
        guard let data = try? readRaw("vpn-settings"),
              let settings = try? JSONDecoder().decode(VpnSettings.self, from: data) else {
            return VpnSettings()
        }
        return settings
    }

    static func saveVpnSettings(_ settings: VpnSettings) throws {
        try writeRaw("vpn-settings", data: try JSONEncoder().encode(settings))
    }

    private static func removeLegacy() throws {
        for key in ["rdp_username", "rdp_domain", "rdp_host"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try deleteRaw("rdp-password")
    }

    static func forget() throws {
        try removeLegacy()
        try deleteRaw("login")
        try deleteRaw("vpn-settings")
        VpnCookieCache.clear()
        try VpnVault.clear()
    }
}
