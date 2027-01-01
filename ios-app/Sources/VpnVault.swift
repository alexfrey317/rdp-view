import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum TOTP {
    enum Algorithm: String {
        case sha1 = "SHA1"
        case sha256 = "SHA256"
        case sha512 = "SHA512"
    }

    struct Key {
        let secret: Data
        let digits: Int
        let period: TimeInterval
        let algorithm: Algorithm
    }

    static func parse(_ raw: String) -> Key? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.lowercased().hasPrefix("otpauth://") {
            guard let components = URLComponents(string: trimmed),
                  components.host?.lowercased() == "totp",
                  let items = components.queryItems else {
                return nil
            }
            let params = Dictionary(
                items.map { item in (item.name.lowercased(), item.value ?? "") },
                uniquingKeysWith: { _, latest in latest }
            )
            guard let secretStr = params["secret"], let secret = decodeBase32(secretStr) else {
                return nil
            }
            let digits: Int
            if let rawDigits = params["digits"] {
                guard let parsed = Int(rawDigits), parsed == 6 || parsed == 8 else { return nil }
                digits = parsed
            } else {
                digits = 6
            }
            let period: TimeInterval
            if let rawPeriod = params["period"] {
                guard let parsed = Double(rawPeriod), parsed.isFinite, parsed >= 5, parsed <= 300 else {
                    return nil
                }
                period = parsed
            } else {
                period = 30
            }
            let algo: Algorithm
            if let rawAlgo = params["algorithm"] {
                guard let parsed = Algorithm(rawValue: rawAlgo.uppercased()) else { return nil }
                algo = parsed
            } else {
                algo = .sha1
            }
            return Key(secret: secret, digits: digits, period: period, algorithm: algo)
        }

        guard let secret = decodeBase32(trimmed) else { return nil }
        return Key(secret: secret, digits: 6, period: 30, algorithm: .sha1)
    }

    static func code(for key: Key, at now: Date = Date()) -> String {
        let counter = UInt64(floor(now.timeIntervalSince1970 / key.period))
        var bigEndian = counter.bigEndian
        let msg = withUnsafeBytes(of: &bigEndian) { Data($0) }
        let sym = SymmetricKey(data: key.secret)

        let digest: [UInt8]
        switch key.algorithm {
        case .sha1:
            digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: sym))
        case .sha256:
            digest = Array(HMAC<SHA256>.authenticationCode(for: msg, using: sym))
        case .sha512:
            digest = Array(HMAC<SHA512>.authenticationCode(for: msg, using: sym))
        }

        let offset = Int(digest[digest.count - 1] & 0x0f)
        let truncated =
            (UInt32(digest[offset] & 0x7f) << 24) |
            (UInt32(digest[offset + 1]) << 16) |
            (UInt32(digest[offset + 2]) << 8) |
            UInt32(digest[offset + 3])
        var modulus: UInt32 = 1
        for _ in 0..<key.digits { modulus *= 10 }
        return String(format: "%0*u", key.digits, truncated % modulus)
    }

    static func secondsRemaining(for key: Key, at now: Date = Date()) -> Int {
        let elapsed = now.timeIntervalSince1970.truncatingRemainder(dividingBy: key.period)
        return max(0, Int(ceil(key.period - elapsed)))
    }

    private static func decodeBase32(_ input: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var lookup = [Character: UInt8](minimumCapacity: 32)
        for (i, ch) in alphabet.enumerated() { lookup[ch] = UInt8(i) }

        var cleaned = ""
        for ch in input.uppercased() {
            if ch == " " || ch == "-" || ch == "=" { continue }
            guard lookup[ch] != nil else { return nil }
            cleaned.append(ch)
        }
        guard !cleaned.isEmpty else { return nil }

        var bytes = Data()
        var buffer: UInt32 = 0
        var bitsLeft = 0
        for ch in cleaned {
            guard let val = lookup[ch] else { return nil }
            buffer = (buffer << 5) | UInt32(val)
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                bytes.append(UInt8((buffer >> bitsLeft) & 0xff))
            }
        }
        return bytes.isEmpty ? nil : bytes
    }
}

enum VpnVaultError: LocalizedError {
    case biometryUnavailable(String)
    case cancelled
    case notConfigured
    case invalidTotp
    case storageFailed(String)

    var errorDescription: String? {
        switch self {
        case .biometryUnavailable(let msg): return msg
        case .cancelled: return "Authentication cancelled."
        case .notConfigured: return "No VPN credentials saved in Face ID vault."
        case .invalidTotp: return "Invalid authenticator secret. Use a Base32 key or otpauth://totp/ URI."
        case .storageFailed(let msg): return msg
        }
    }
}

/// Single-use unlocked credentials held only for the duration of one SSO login.
final class VpnLoginApproval {
    let account: String
    private var password: String?
    private var totpKey: TOTP.Key?
    private let expiresAt: Date

    init(account: String, password: String, totpKey: TOTP.Key?) {
        self.account = account
        self.password = password
        self.totpKey = totpKey
        self.expiresAt = Date().addingTimeInterval(90)
    }

    static func ephemeral(account: String, password: String, totpSecret: String) -> VpnLoginApproval {
        let trimmed = totpSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        return VpnLoginApproval(
            account: account,
            password: password,
            totpKey: trimmed.isEmpty ? nil : TOTP.parse(trimmed)
        )
    }

    var isExpired: Bool { Date() >= expiresAt }
    var hasTotp: Bool {
        if isExpired {
            invalidate()
            return false
        }
        return totpKey != nil
    }

    func takePassword() -> String? {
        if isExpired {
            invalidate()
            return nil
        }
        guard let value = password else { return nil }
        password = nil
        return value
    }

    func peekTotpKey() -> TOTP.Key? {
        if isExpired {
            invalidate()
            return nil
        }
        return totpKey
    }

    func takeTotpKey() -> TOTP.Key? {
        if isExpired {
            invalidate()
            return nil
        }
        guard let key = totpKey else { return nil }
        totpKey = nil
        return key
    }

    func invalidate() {
        password = nil
        totpKey = nil
    }
}

/// Stores the VPN password and optional TOTP secret sealed behind Secure Enclave + Face ID.
/// Both secrets share one derived symmetric key (with distinct AES-GCM AADs) so unlocking
/// requires exactly one Secure Enclave key agreement and one Face ID prompt.
enum VpnVault {
    private static let service = "com.alexfrey317.rdpview.vpn-vault"
    private static let recordAccount = "vpn-record-v1"
    private static let hkdfSalt = Data("com.alexfrey317.rdpview.vpn-vault/v1".utf8)
    private static let hkdfInfo = Data("rdpview.vpn.vault.v1".utf8)

    private struct VaultRecord: Codable {
        let account: String
        let wrappedKey: Data
        let peerPublicKey: Data
        let sealedPassword: Data
        let sealedTotp: Data?
    }

    private struct SimulatorRecord: Codable {
        let account: String
        let password: String
        let totp: String?
    }

    static var biometryLabel: String {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            return "Face ID"
        }
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default:
            if #available(iOS 17.0, *), ctx.biometryType == .opticID {
                return "Optic ID"
            }
            return "Biometrics"
        }
    }

    static var hasCredentials: Bool {
        (try? readItem(account: recordAccount)) != nil
    }

    static var hasTotp: Bool {
        guard let data = try? readItem(account: recordAccount) else { return false }
        #if targetEnvironment(simulator)
        return (try? JSONDecoder().decode(SimulatorRecord.self, from: data))?.totp != nil
        #else
        return (try? JSONDecoder().decode(VaultRecord.self, from: data))?.sealedTotp != nil
        #endif
    }

    static func save(account: String, password: String, totpSecret: String) throws {
        let cleanAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAccount.isEmpty, !password.isEmpty else {
            throw VpnVaultError.storageFailed("VPN username and password are required.")
        }
        let cleanTotp = totpSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTotp.isEmpty && TOTP.parse(cleanTotp) == nil {
            throw VpnVaultError.invalidTotp
        }

        #if targetEnvironment(simulator)
        let record = SimulatorRecord(
            account: cleanAccount,
            password: password,
            totp: cleanTotp.isEmpty ? nil : cleanTotp
        )
        try writeItem(account: recordAccount, data: try JSONEncoder().encode(record))
        #else
        guard SecureEnclave.isAvailable else {
            throw VpnVaultError.biometryUnavailable("Secure Enclave is not available on this device.")
        }
        var cfError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet],
            &cfError
        ) else {
            let msg = cfError?.takeRetainedValue().localizedDescription ?? "Access control creation failed."
            throw VpnVaultError.storageFailed(msg)
        }
        let hardware = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        let sender = P256.KeyAgreement.PrivateKey()
        let symKey = deriveKey(try sender.sharedSecretFromKeyAgreement(with: hardware.publicKey))

        guard let sealedPassword = try AES.GCM.seal(
            Data(password.utf8),
            using: symKey,
            authenticating: Data(cleanAccount.utf8)
        ).combined else {
            throw VpnVaultError.storageFailed("AES-GCM sealing failed.")
        }

        var sealedTotp: Data?
        if !cleanTotp.isEmpty {
            guard let box = try AES.GCM.seal(
                Data(cleanTotp.utf8),
                using: symKey,
                authenticating: Data("totp:\(cleanAccount)".utf8)
            ).combined else {
                throw VpnVaultError.storageFailed("AES-GCM sealing failed.")
            }
            sealedTotp = box
        }

        let record = VaultRecord(
            account: cleanAccount,
            wrappedKey: hardware.dataRepresentation,
            peerPublicKey: sender.publicKey.x963Representation,
            sealedPassword: sealedPassword,
            sealedTotp: sealedTotp
        )
        try writeItem(account: recordAccount, data: try JSONEncoder().encode(record))
        #endif
    }

    static func approve(account: String) async throws -> VpnLoginApproval {
        let cleanAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        let secrets = try await openRawSecrets(
            expectedAccount: cleanAccount,
            reason: "Unlock VPN credentials for \(cleanAccount)"
        )
        let totpKey = secrets.totp.flatMap(TOTP.parse)
        return VpnLoginApproval(account: cleanAccount, password: secrets.password, totpKey: totpKey)
    }

    /// Updates saved VPN credentials without silently wiping an existing password or TOTP secret.
    /// Unlocks the existing Secure Enclave record once when preserving a previously stored secret.
    static func update(
        previousAccount: String,
        newAccount: String,
        newPassword: String,
        newTotpSecret: String,
        removeTotp: Bool = false
    ) async throws {
        let cleanPrev = previousAccount.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = newAccount.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTotp = newTotpSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTotp.isEmpty && TOTP.parse(cleanTotp) == nil {
            throw VpnVaultError.invalidTotp
        }

        // Never carry either factor across accounts.
        if cleanPrev.lowercased() != cleanNew.lowercased() {
            guard !newPassword.isEmpty else {
                throw VpnVaultError.storageFailed("Enter the new account’s VPN password.")
            }
            try save(account: cleanNew, password: newPassword, totpSecret: removeTotp ? "" : cleanTotp)
            return
        }

        let needExistingPassword = newPassword.isEmpty
        let needExistingTotp = !removeTotp && cleanTotp.isEmpty && hasTotp

        if !needExistingPassword && !needExistingTotp {
            try save(account: cleanNew, password: newPassword, totpSecret: removeTotp ? "" : cleanTotp)
            return
        }

        guard hasCredentials else {
            if !cleanTotp.isEmpty {
                throw VpnVaultError.storageFailed("Enter your VPN password to save an authenticator secret.")
            }
            return
        }

        let existing = try await openRawSecrets(
            expectedAccount: cleanPrev.isEmpty ? cleanNew : cleanPrev,
            reason: "Unlock saved VPN credentials to update Settings"
        )
        let mergedPassword = newPassword.isEmpty ? existing.password : newPassword
        let mergedTotp: String
        if removeTotp {
            mergedTotp = ""
        } else if !cleanTotp.isEmpty {
            mergedTotp = cleanTotp
        } else {
            mergedTotp = existing.totp ?? ""
        }
        try save(account: cleanNew, password: mergedPassword, totpSecret: mergedTotp)
    }

    private static func openRawSecrets(
        expectedAccount: String,
        reason: String
    ) async throws -> (password: String, totp: String?) {
        guard let raw = try readItem(account: recordAccount) else {
            throw VpnVaultError.notConfigured
        }

        #if targetEnvironment(simulator)
        let record = try JSONDecoder().decode(SimulatorRecord.self, from: raw)
        guard record.account.lowercased() == expectedAccount.lowercased(), !record.password.isEmpty else {
            throw VpnVaultError.notConfigured
        }
        return (record.password, record.totp)
        #else
        guard SecureEnclave.isAvailable else {
            throw VpnVaultError.biometryUnavailable("Secure Enclave is not available on this device.")
        }
        let record = try JSONDecoder().decode(VaultRecord.self, from: raw)
        guard record.account.lowercased() == expectedAccount.lowercased() else {
            throw VpnVaultError.storageFailed("Saved VPN credentials are for a different username. Update them in Settings.")
        }

        let ctx = LAContext()
        ctx.localizedFallbackTitle = ""
        ctx.localizedReason = reason
        ctx.touchIDAuthenticationAllowableReuseDuration = 0
        var authErr: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authErr) else {
            throw VpnVaultError.biometryUnavailable(
                authErr?.localizedDescription ?? "Enable Face ID or Touch ID in iOS Settings to unlock saved VPN credentials."
            )
        }

        // Run Secure Enclave key agreement off the MainActor and propagate cancellation to both task & LAContext.
        let worker = Task.detached(priority: .userInitiated) { () throws -> (password: String, totp: String?) in
            defer { ctx.invalidate() }
            if Task.isCancelled {
                throw VpnVaultError.cancelled
            }
            let symKey: SymmetricKey
            do {
                let hardware = try SecureEnclave.P256.KeyAgreement.PrivateKey(
                    dataRepresentation: record.wrappedKey,
                    authenticationContext: ctx
                )
                let peer = try P256.KeyAgreement.PublicKey(x963Representation: record.peerPublicKey)
                let shared = try hardware.sharedSecretFromKeyAgreement(with: peer)
                symKey = deriveKey(shared)
            } catch {
                if isBiometryCancel(error) || Task.isCancelled {
                    throw VpnVaultError.cancelled
                }
                throw VpnVaultError.storageFailed(
                    "Couldn’t unlock VPN credentials. If biometrics changed, re-save them in Settings."
                )
            }
            if Task.isCancelled {
                throw VpnVaultError.cancelled
            }

            let passData = try AES.GCM.open(
                AES.GCM.SealedBox(combined: record.sealedPassword),
                using: symKey,
                authenticating: Data(record.account.utf8)
            )
            guard let password = String(data: passData, encoding: .utf8), !password.isEmpty else {
                throw VpnVaultError.storageFailed("Stored VPN password is corrupted.")
            }

            var totpStr: String?
            if let sealedTotp = record.sealedTotp {
                let totpData = try AES.GCM.open(
                    AES.GCM.SealedBox(combined: sealedTotp),
                    using: symKey,
                    authenticating: Data("totp:\(record.account)".utf8)
                )
                if let decoded = String(data: totpData, encoding: .utf8), !decoded.isEmpty {
                    totpStr = decoded
                }
            }
            return (password, totpStr)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
            ctx.invalidate()
        }
        #endif
    }

    static func clear() throws {
        try deleteItem(account: recordAccount)
    }

    // MARK: - Secure Enclave Crypto

    #if !targetEnvironment(simulator)
    private static func deriveKey(_ shared: SharedSecret) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: hkdfSalt,
            sharedInfo: hkdfInfo,
            outputByteCount: 32
        )
    }

    private static func isBiometryCancel(_ error: Error) -> Bool {
        if let laErr = error as? LAError {
            return laErr.code == .userCancel || laErr.code == .systemCancel || laErr.code == .appCancel
        }
        let ns = error as NSError
        if ns.domain == LAErrorDomain {
            return ns.code == LAError.userCancel.rawValue
                || ns.code == LAError.systemCancel.rawValue
                || ns.code == LAError.appCancel.rawValue
        }
        if ns.domain == NSOSStatusErrorDomain && ns.code == Int(errSecUserCanceled) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isBiometryCancel(underlying)
        }
        return false
    }
    #endif

    // MARK: - Keychain Helpers

    private static func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func readItem(account: String) throws -> Data? {
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw VpnVaultError.storageFailed("Couldn’t read VPN vault item (OSStatus \(status)).")
        }
        return data
    }

    private static func writeItem(account: String, data: Data) throws {
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery(account) as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            let item = baseQuery(account).merging(attrs) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw VpnVaultError.storageFailed("Couldn’t save VPN vault item (OSStatus \(status)).")
        }
    }

    private static func deleteItem(account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VpnVaultError.storageFailed("Couldn’t remove VPN vault item (OSStatus \(status)).")
        }
    }
}
