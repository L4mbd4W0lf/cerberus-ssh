import Foundation
import Security
import CryptoKit
import CerberusModels

/// Abstraction over data-key storage so the vault can be tested without a Keychain.
public protocol DataKeyStore: Sendable {
    func loadKey() throws -> SymmetricKey?
    func storeKey(_ key: SymmetricKey, synchronizable: Bool) throws
    func deleteKey() throws
    /// Moves the existing key between device-only and synchronized storage.
    func setSynchronizable(_ synchronizable: Bool) throws
    /// Whether the key is in iCloud Keychain.
    func keyIsSynchronizable() throws -> Bool
    /// Every distinct key held, the one to seal with first. Normally one; two when a key arrived from another Mac while
    /// this Mac already had its own, in which case anything sealed under either must still open.
    func loadAllKeys() throws -> [SymmetricKey]
    /// The key in iCloud Keychain and the one on this Mac only, each `nil` if there is none. They are the same key
    /// when the key was moved between the two, and different ones in the case ``loadAllKeys()`` describes.
    func loadKeyVariants() throws -> (shared: SymmetricKey?, local: SymmetricKey?)
    /// Removes the key from iCloud Keychain, leaving this Mac's own. Only for after everything sealed under the
    /// iCloud key has been sealed under this Mac's (see ``VaultKeyMerge``): it is removed from the other Macs too.
    func discardSharedKey() throws
}

public extension DataKeyStore {
    func keyIsSynchronizable() throws -> Bool { false }
    func loadAllKeys() throws -> [SymmetricKey] { try loadKey().map { [$0] } ?? [] }
    func loadKeyVariants() throws -> (shared: SymmetricKey?, local: SymmetricKey?) { (nil, try loadKey()) }
    func discardSharedKey() throws {}
}

/// Keychain implementation of ``DataKeyStore``.
///
/// The key is written with `kSecAttrSynchronizable = false` on a fresh install, so
/// nothing leaves the Mac until vault sync is explicitly enabled. Promoting the key
/// rewrites the Keychain item only; vault ciphertext is untouched, so toggling sync
/// is never a migration.
///
/// With a `legacyService`, a key found only under that older name is moved to `service` the first time it is read
/// (see ``app``): copied, read back, and only then removed from the old name. A key the Keychain will not hand over
/// (the person denied the prompt) is an error, never "no key", so the vault cannot make a fresh one in its place.
public struct KeychainDataKeyStore: DataKeyStore {
    public let service: String
    public let account: String
    /// Where builds under the old bundle identifier kept the key.
    public let legacyService: String?

    public static let defaultService = "com.mythicalsoft.CerberusSSH.vault"
    /// The service of builds identified as `com.cerberusssh`, before the move to `com.mythicalsoft.CerberusSSH`.
    public static let legacyDefaultService = "com.cerberusssh.vault"
    public static let defaultAccount = "vault-data-key-v1"

    /// The app's own store: the default name, taking over a key left under the old one.
    public static let app = KeychainDataKeyStore(legacyService: legacyDefaultService)

    public init(
        service: String = KeychainDataKeyStore.defaultService,
        account: String = KeychainDataKeyStore.defaultAccount,
        legacyService: String? = nil
    ) {
        self.service = service
        self.account = account
        self.legacyService = legacyService
    }

    private func baseQuery(service: String, synchronizable: Bool?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        query[kSecAttrSynchronizable as String] = switch synchronizable {
        case .some(let value): value ? kCFBooleanTrue! : kCFBooleanFalse!
        case .none: kSecAttrSynchronizableAny as Any
        }
        // Synchronizable items live in the data-protection keychain.
        if synchronizable == true { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    /// One variant's key: `nil` if that variant has none, under the current name or the old one.
    private func readKey(synchronizable: Bool) throws -> SymmetricKey? {
        if let key = try readKey(service: service, synchronizable: synchronizable) { return key }
        guard let legacyService else { return nil }
        return try adopt(from: legacyService, synchronizable: synchronizable)
    }

    /// One variant's key under one name. A build with no keychain access group cannot even look for the synchronized
    /// variant, which then simply has none.
    private func readKey(service: String, synchronizable: Bool) throws -> SymmetricKey? {
        var query = baseQuery(service: service, synchronizable: synchronizable)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw VaultError.corruptPayload }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            return nil
        case errSecMissingEntitlement where synchronizable:
            return nil
        default:
            throw VaultError.keychainFailure(status)
        }
    }

    /// Moves one variant of the key from the old name to the current one. The old item goes only once the new one
    /// reads back with the same bytes; if removing it fails, both names hold the same key, which is harmless.
    private func adopt(from legacy: String, synchronizable: Bool) throws -> SymmetricKey? {
        let variant = synchronizable ? "iCloud Keychain" : "this Mac"
        let key: SymmetricKey
        do {
            guard let found = try readKey(service: legacy, synchronizable: synchronizable) else { return nil }
            key = found
            try write(key, service: service, synchronizable: synchronizable)
            guard let copy = try readKey(service: service, synchronizable: synchronizable), Self.same(copy, key) else {
                throw VaultError.keychainFailure(errSecDecode)
            }
        } catch {
            CerberusLog.caught(error, note: "moving the vault key (\(variant)) from \(legacy) to \(service)")
            throw error
        }
        do {
            try delete(service: legacy, synchronizable: synchronizable)
            CerberusLog.info("vault", "moved the vault key (\(variant)) from \(legacy) to \(service)")
        } catch {
            CerberusLog.caught(error, note: "the vault key (\(variant)) is now under \(service); removing it from \(legacy)")
        }
        return key
    }

    /// The synchronized key first (it is the one the person chose to share), then this Mac's own if it differs.
    public func loadAllKeys() throws -> [SymmetricKey] {
        var keys: [SymmetricKey] = []
        for variant in [true, false] {
            guard let key = try readKey(synchronizable: variant) else { continue }
            if !keys.contains(where: { Self.same($0, key) }) { keys.append(key) }
        }
        return keys
    }

    public func loadKey() throws -> SymmetricKey? { try loadAllKeys().first }

    public func loadKeyVariants() throws -> (shared: SymmetricKey?, local: SymmetricKey?) {
        (try readKey(synchronizable: true), try readKey(synchronizable: false))
    }

    /// Removes the shared key under every name, so an old one cannot come back as if it were new.
    public func discardSharedKey() throws {
        for name in names { try delete(service: name, synchronizable: true) }
    }

    public func keyIsSynchronizable() throws -> Bool { try readKey(synchronizable: true) != nil }

    private var names: [String] { [service] + (legacyService.map { [$0] } ?? []) }

    private static func same(_ a: SymmetricKey, _ b: SymmetricKey) -> Bool {
        a.withUnsafeBytes { Data($0) } == b.withUnsafeBytes { Data($0) }
    }

    /// Adds the key as one variant under one name, or replaces it in place.
    private func write(_ key: SymmetricKey, service: String, synchronizable: Bool) throws {
        var keyData = key.withUnsafeBytes { Data($0) }
        defer { SecretWipe.wipe(&keyData) }
        let accessible = synchronizable
            ? kSecAttrAccessibleAfterFirstUnlock
            : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        var attributes = baseQuery(service: service, synchronizable: synchronizable)
        attributes[kSecValueData as String] = keyData
        attributes[kSecAttrAccessible as String] = accessible

        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(
                baseQuery(service: service, synchronizable: synchronizable) as CFDictionary,
                [
                    kSecValueData as String: keyData,
                    kSecAttrAccessible as String: accessible,
                ] as CFDictionary
            )
        }
        guard status == errSecSuccess else { throw VaultError.keychainFailure(status) }
    }

    /// Removes one variant under one name; one that is not there is fine.
    private func delete(service: String, synchronizable: Bool) throws {
        let status = SecItemDelete(baseQuery(service: service, synchronizable: synchronizable) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound
                || (synchronizable && status == errSecMissingEntitlement) else {
            throw VaultError.keychainFailure(status)
        }
    }

    /// Writes the key without ever leaving a window in which no copy exists.
    ///
    /// `kSecAttrSynchronizable` is part of a Keychain item's primary key, so the
    /// device-only and synchronized variants can coexist. The target variant is
    /// therefore written (or updated in place) *first*, and only then is the other
    /// variant removed. A failure at any point leaves at least one intact copy;
    /// `loadKey` reads either, and both hold the same bytes.
    public func storeKey(_ key: SymmetricKey, synchronizable: Bool) throws {
        try write(key, service: service, synchronizable: synchronizable)

        // The other variant goes only if it holds this same key. A different key there (one that came from another
        // Mac) stays: the secrets sealed under it must still open, and deleting it would lose them for good.
        if let other = try readKey(synchronizable: !synchronizable), Self.same(other, key) {
            try delete(service: service, synchronizable: !synchronizable)
        }
    }

    /// Removes the key under every name, so erasing the vault cannot leave an old key to be taken over later.
    public func deleteKey() throws {
        for name in names {
            for synchronizable in [true, false] { try delete(service: name, synchronizable: synchronizable) }
        }
    }

    public func setSynchronizable(_ synchronizable: Bool) throws {
        guard let key = try loadKey() else { throw VaultError.dataKeyMissing }
        // Moving a key onto a different one already there would overwrite it, and everything sealed under it would be lost.
        if let existing = try readKey(synchronizable: synchronizable), !Self.same(existing, key) {
            throw VaultError.dataKeyConflict
        }
        try storeKey(key, synchronizable: synchronizable)
    }
}

/// In-memory ``DataKeyStore`` for tests and previews.
public final class InMemoryDataKeyStore: DataKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey?
    private(set) public var isSynchronizable = false

    public init(key: SymmetricKey? = SymmetricKey(size: .bits256)) {
        self.key = key
    }

    public func loadKey() throws -> SymmetricKey? {
        lock.withLock { key }
    }

    public func storeKey(_ newKey: SymmetricKey, synchronizable: Bool) throws {
        lock.withLock {
            key = newKey
            isSynchronizable = synchronizable
        }
    }

    public func deleteKey() throws {
        lock.withLock { key = nil }
    }

    public func keyIsSynchronizable() throws -> Bool { lock.withLock { key != nil && isSynchronizable } }

    public func setSynchronizable(_ synchronizable: Bool) throws {
        try lock.withLock {
            guard key != nil else { throw VaultError.dataKeyMissing }
            isSynchronizable = synchronizable
        }
    }
}
