import Testing
import Foundation
import CryptoKit
@testable import CerberusVault

/// Whether this process may use the Keychain. An unsigned `swift test` runner gets
/// errSecMissingEntitlement (-34018); a signed Xcode test host does not.
private let keychainAvailable: Bool = {
    let probe = KeychainDataKeyStore(
        service: "com.cerberusssh.tests.probe.\(UUID().uuidString)",
        account: "probe"
    )
    defer { try? probe.deleteKey() }
    do {
        try probe.storeKey(SymmetricKey(size: .bits256), synchronizable: false)
        return true
    } catch {
        return false
    }
}()

/// Exercises the real Keychain under a throwaway service name.
@Suite("Keychain data key store", .serialized, .enabled(if: keychainAvailable))
struct KeychainDataKeyStoreTests {
    private func makeStore() -> KeychainDataKeyStore {
        KeychainDataKeyStore(
            service: "com.cerberusssh.tests.\(UUID().uuidString)",
            account: "data-key"
        )
    }

    private func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    @Test("A stored key reads back unchanged")
    func roundTrip() throws {
        let store = makeStore()
        defer { try? store.deleteKey() }
        let key = SymmetricKey(size: .bits256)
        try store.storeKey(key, synchronizable: false)
        #expect(try store.loadKey().map(bytes) == bytes(key))
    }

    @Test("Storing twice replaces the key in place")
    func overwrite() throws {
        let store = makeStore()
        defer { try? store.deleteKey() }
        try store.storeKey(SymmetricKey(size: .bits256), synchronizable: false)
        let second = SymmetricKey(size: .bits256)
        try store.storeKey(second, synchronizable: false)
        #expect(try store.loadKey().map(bytes) == bytes(second))
    }

    @Test("Promoting to synchronizable keeps the same key and leaves one item")
    func promoteKeepsKey() throws {
        let store = makeStore()
        defer { try? store.deleteKey() }
        let key = SymmetricKey(size: .bits256)
        try store.storeKey(key, synchronizable: false)
        try store.setSynchronizable(false)
        #expect(try store.loadKey().map(bytes) == bytes(key))
    }

    @Test("Promoting a missing key reports that the key is missing")
    func promoteMissing() {
        let store = makeStore()
        #expect(throws: VaultError.dataKeyMissing) {
            try store.setSynchronizable(true)
        }
    }

    // MARK: Moving from an old service name

    private func makePair() -> (old: KeychainDataKeyStore, new: KeychainDataKeyStore) {
        let suffix = UUID().uuidString
        let old = KeychainDataKeyStore(service: "com.cerberusssh.tests.old.\(suffix)", account: "data-key")
        let new = KeychainDataKeyStore(
            service: "com.cerberusssh.tests.new.\(suffix)", account: "data-key", legacyService: old.service
        )
        return (old, new)
    }

    @Test("A key only under the old name is moved to the new one")
    func adoptsLegacyKey() throws {
        let (old, new) = makePair()
        defer { try? new.deleteKey() }
        let key = SymmetricKey(size: .bits256)
        try old.storeKey(key, synchronizable: false)

        #expect(try new.loadKey().map(bytes) == bytes(key))
        #expect(try old.loadKey() == nil)
        let plain = KeychainDataKeyStore(service: new.service, account: new.account)
        #expect(try plain.loadKey().map(bytes) == bytes(key))
    }

    @Test("A key already under the new name wins, and the old one is left alone")
    func newNameWins() throws {
        let (old, new) = makePair()
        defer { try? new.deleteKey() }
        let current = SymmetricKey(size: .bits256)
        let stale = SymmetricKey(size: .bits256)
        try new.storeKey(current, synchronizable: false)
        try old.storeKey(stale, synchronizable: false)

        #expect(try new.loadKey().map(bytes) == bytes(current))
        #expect(try old.loadKey().map(bytes) == bytes(stale))
    }

    @Test("Deleting removes the key under the old name too")
    func deleteCoversLegacy() throws {
        let (old, new) = makePair()
        try old.storeKey(SymmetricKey(size: .bits256), synchronizable: false)
        try new.deleteKey()
        #expect(try old.loadKey() == nil)
        #expect(try new.loadKey() == nil)
    }

    @Test("Preparing the vault takes over the old key rather than making a new one")
    func vaultPrepareAdopts() async throws {
        let (old, new) = makePair()
        defer { try? new.deleteKey() }
        let key = SymmetricKey(size: .bits256)
        try old.storeKey(key, synchronizable: false)
        let vault = Vault(keyStore: new)
        try await vault.prepare()
        #expect(try new.loadKey().map(bytes) == bytes(key))
    }
}
