import Foundation
import Security
import CerberusModels

/// Where a backup passphrase may be remembered, if the user opts in.
///
/// A convenience only: the passphrase is what makes a `.cerberusvault` file readable on
/// another Mac, so remembering it here protects nothing if this Mac is the one lost.
public protocol ExportPassphraseStore: Sendable {
    func load() throws -> String?
    func save(_ passphrase: String) throws
    func forget() throws
    /// Whether the saved passphrase is shared with the person's other Macs through iCloud Keychain.
    func isShared() throws -> Bool
    /// Moves the saved passphrase between "this Mac only" and "iCloud Keychain". Does nothing when none is saved.
    func setShared(_ shared: Bool) throws
}

/// Keeps the passphrase in the Keychain: by default device-only, never synchronized, readable only while the Mac is
/// unlocked. When the person chooses to share it (`shareOnSave`), it is written as a synchronizable item instead, which
/// iCloud Keychain (end-to-end encrypted) carries to their other Macs; it needs a build signed with a keychain access
/// group, and without one the passphrase stays on this Mac.
///
/// With a `legacyService`, a passphrase found only under that older name is moved to `service` when first read, the
/// same way ``KeychainDataKeyStore`` moves the vault key.
public struct KeychainExportPassphraseStore: ExportPassphraseStore {
    public let service: String
    public let account: String
    /// Where builds under the old bundle identifier kept the passphrase.
    public let legacyService: String?
    /// Asked at each save: should it be written to iCloud Keychain?
    private let shareOnSave: @Sendable () -> Bool

    public static let shareKey = "backupPassphraseShared"
    public static let defaultService = "com.mythicalsoft.CerberusSSH.backup"
    /// The service of builds identified as `com.cerberusssh`.
    public static let legacyDefaultService = "com.cerberusssh.backup"

    /// The app's own store: the default name, taking over a passphrase left under the old one.
    public static var app: KeychainExportPassphraseStore { KeychainExportPassphraseStore(legacyService: legacyDefaultService) }

    public init(
        service: String = KeychainExportPassphraseStore.defaultService, account: String = "export-passphrase",
        legacyService: String? = nil,
        shareOnSave: @escaping @Sendable () -> Bool = { UserDefaults.standard.bool(forKey: KeychainExportPassphraseStore.shareKey) }
    ) {
        self.service = service
        self.account = account
        self.legacyService = legacyService
        self.shareOnSave = shareOnSave
    }

    private enum Variant { case local, shared }

    private func query(_ variant: Variant, service: String? = nil) -> [String: Any] {
        let service = service ?? self.service
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: variant == .shared ? kCFBooleanTrue! : kCFBooleanFalse!,
        ]
        // Synchronizable items live in the data-protection keychain.
        if variant == .shared { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    /// One variant's passphrase, under the current name or the old one.
    private func read(_ variant: Variant) throws -> String? {
        if let text = try read(variant, service: service) { return text }
        guard let legacyService else { return nil }
        let text: String
        do {
            guard let found = try read(variant, service: legacyService) else { return nil }
            text = found
        } catch {
            CerberusLog.caught(error, note: "reading the backup passphrase under \(legacyService)")
            throw error
        }
        // Copied, read back, and only then removed from the old name.
        do {
            try write(text, variant)
            guard try read(variant, service: service) == text else { throw VaultError.keychainFailure(errSecDecode) }
        } catch {
            CerberusLog.caught(error, note: "copying the backup passphrase to \(service)")
            throw error
        }
        do {
            try remove(variant, service: legacyService)
            CerberusLog.info("vault", "moved the backup passphrase from \(legacyService) to \(service)")
        } catch {
            CerberusLog.caught(error, note: "the backup passphrase is now under \(service); removing it from \(legacyService)")
        }
        return text
    }

    private func read(_ variant: Variant, service: String) throws -> String? {
        var request = query(variant, service: service)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
                throw VaultError.corruptPayload
            }
            return text
        case errSecItemNotFound: return nil
        // A build without a keychain access group cannot even look: nothing is shared there.
        case errSecMissingEntitlement where variant == .shared: return nil
        default: throw VaultError.keychainFailure(status)
        }
    }

    private func write(_ passphrase: String, _ variant: Variant) throws {
        var data = Data(passphrase.utf8)
        defer { SecretWipe.wipe(&data) }
        var add = query(variant)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = variant == .shared
            ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(variant) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw VaultError.keychainFailure(status) }
    }

    /// Removes one variant under every name, so an old copy cannot come back as if it were new.
    private func remove(_ variant: Variant) throws {
        for name in [service] + (legacyService.map { [$0] } ?? []) { try remove(variant, service: name) }
    }

    private func remove(_ variant: Variant, service: String) throws {
        let status = SecItemDelete(query(variant, service: service) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound
                || (variant == .shared && status == errSecMissingEntitlement) else { throw VaultError.keychainFailure(status) }
    }

    /// The shared copy when there is one (it is the one the person chose), otherwise this Mac's own.
    public func load() throws -> String? {
        if let shared = try read(.shared) { return shared }
        return try read(.local)
    }

    public func save(_ passphrase: String) throws {
        if shareOnSave() {
            do {
                try write(passphrase, .shared)
                try remove(.local)   // the new copy is in place first; the old one goes after
                return
            } catch VaultError.keychainFailure(let status) where status == errSecMissingEntitlement {
                // This build cannot use iCloud Keychain: keep it on this Mac rather than lose it.
            }
        }
        try write(passphrase, .local)
        try remove(.shared)
    }

    public func forget() throws {
        try remove(.local)
        try remove(.shared)
    }

    public func isShared() throws -> Bool { try read(.shared) != nil }

    public func setShared(_ shared: Bool) throws {
        guard let current = try load() else { return }
        if shared {
            try write(current, .shared)
            try remove(.local)
        } else {
            try write(current, .local)
            try remove(.shared)   // this takes it out of iCloud Keychain for every Mac
        }
    }
}

/// In-memory store for tests and previews.
public final class InMemoryExportPassphraseStore: ExportPassphraseStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var shared = false

    public init(_ value: String? = nil) { self.value = value }

    public func load() throws -> String? { lock.withLock { value } }
    public func save(_ passphrase: String) throws { lock.withLock { value = passphrase } }
    public func forget() throws { lock.withLock { value = nil; shared = false } }
    public func isShared() throws -> Bool { lock.withLock { shared && value != nil } }
    public func setShared(_ shared: Bool) throws { lock.withLock { if value != nil { self.shared = shared } } }
}
