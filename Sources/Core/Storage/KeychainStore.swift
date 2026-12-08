import CryptoKit
import Foundation
import Security

/// Persists SMB server passwords.
/// Uses iOS Keychain when available and automatically falls back to an AES-GCM encrypted
/// file inside the app's private sandbox container (essential on TrollStore builds where
/// `SecItemAdd` may fail with `errSecMissingEntitlement` / `-34018`).
enum KeychainStore {
    private static let service = "com.langallery.smbphotos.credentials"
    private static let vaultLock = NSLock()

    static func savePassword(_ password: String, for serverID: UUID) {
        let account = serverID.uuidString
        deleteFromKeychain(account: account)
        deleteFromVault(account: account)

        guard !password.isEmpty, let data = password.data(using: .utf8) else {
            return
        }

        // 1. Try iOS Keychain first and verify read-back
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecSuccess, loadFromKeychain(account: account) == password {
            return
        }

        // 2. Fallback: AES-GCM encrypted local vault in private Application Support directory
        saveToVault(password: password, account: account)
    }

    static func loadPassword(for serverID: UUID) -> String {
        let account = serverID.uuidString
        if let fromKeychain = loadFromKeychain(account: account), !fromKeychain.isEmpty {
            return fromKeychain
        }
        return loadFromVault(account: account) ?? ""
    }

    static func deletePassword(for serverID: UUID) {
        let account = serverID.uuidString
        deleteFromKeychain(account: account)
        deleteFromVault(account: account)
    }

    // MARK: - Keychain Helpers

    private static func loadFromKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let password = String(data: data, encoding: .utf8) else {
            return nil
        }
        return password
    }

    private static func deleteFromKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Encrypted Sandbox Vault Fallback (TrollStore-safe)

    private static var vaultDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("LanGallery", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static var vaultKeyURL: URL {
        vaultDirectoryURL.appendingPathComponent(".vault.key", isDirectory: false)
    }

    private static var vaultDataURL: URL {
        vaultDirectoryURL.appendingPathComponent("credentials.vault", isDirectory: false)
    }

    private static func loadOrCreateVaultKey() -> SymmetricKey? {
        let fm = FileManager.default
        if let existing = try? Data(contentsOf: vaultKeyURL), existing.count == 32 {
            return SymmetricKey(data: existing)
        }
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        do {
            try raw.write(to: vaultKeyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = vaultKeyURL
            try? mutableURL.setResourceValues(values)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultKeyURL.path)
            return key
        } catch {
            return nil
        }
    }

    private static func readVaultMapLocked(key: SymmetricKey) -> [String: String] {
        guard let cipherData = try? Data(contentsOf: vaultDataURL),
              let sealedBox = try? AES.GCM.SealedBox(combined: cipherData),
              let plainData = try? AES.GCM.open(sealedBox, using: key),
              let dict = try? JSONDecoder().decode([String: String].self, from: plainData) else {
            return [:]
        }
        return dict
    }

    private static func writeVaultMapLocked(_ map: [String: String], key: SymmetricKey) {
        guard let plainData = try? JSONEncoder().encode(map),
              let sealed = try? AES.GCM.seal(plainData, using: key),
              let combined = sealed.combined else {
            return
        }
        do {
            try combined.write(to: vaultDataURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = vaultDataURL
            try? mutableURL.setResourceValues(values)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultDataURL.path)
        } catch {}
    }

    private static func saveToVault(password: String, account: String) {
        vaultLock.lock()
        defer { vaultLock.unlock() }
        guard let key = loadOrCreateVaultKey() else { return }
        var map = readVaultMapLocked(key: key)
        map[account] = password
        writeVaultMapLocked(map, key: key)
    }

    private static func loadFromVault(account: String) -> String? {
        vaultLock.lock()
        defer { vaultLock.unlock() }
        guard let key = loadOrCreateVaultKey() else { return nil }
        let map = readVaultMapLocked(key: key)
        return map[account]
    }

    private static func deleteFromVault(account: String) {
        vaultLock.lock()
        defer { vaultLock.unlock() }
        guard FileManager.default.fileExists(atPath: vaultDataURL.path),
              let key = loadOrCreateVaultKey() else { return }
        var map = readVaultMapLocked(key: key)
        if map.removeValue(forKey: account) != nil {
            writeVaultMapLocked(map, key: key)
        }
    }
}
