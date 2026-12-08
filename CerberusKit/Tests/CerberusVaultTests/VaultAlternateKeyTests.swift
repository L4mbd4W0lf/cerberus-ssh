import Testing
import Foundation
import CryptoKit
@testable import CerberusVault

/// Two vault keys at once: this Mac's own, and the one iCloud Keychain delivered from another Mac.
@Suite("Vault with more than one key")
struct VaultAlternateKeyTests {
    private final class Keys: DataKeyStore, @unchecked Sendable {
        var keys: [SymmetricKey]
        init(_ keys: [SymmetricKey]) { self.keys = keys }
        func loadKey() throws -> SymmetricKey? { keys.first }
        func loadAllKeys() throws -> [SymmetricKey] { keys }
        func storeKey(_ key: SymmetricKey, synchronizable: Bool) throws { keys = [key] }
        func deleteKey() throws { keys = [] }
        func setSynchronizable(_ synchronizable: Bool) throws {}
    }

    private let mine = SymmetricKey(size: .bits256)
    private let theirs = SymmetricKey(size: .bits256)

    @Test("A secret sealed under the other Mac's key still opens, and new ones use the first key")
    func opensUnderEitherKey() async throws {
        let id = UUID()
        let fromOtherMac = try await Vault(keyStore: Keys([theirs])).seal(.password("from-the-other-mac"), id: id)

        let vault = Vault(keyStore: Keys([mine, theirs]))
        try await vault.prepare()
        #expect(try await vault.reveal(fromOtherMac, id: id) == .password("from-the-other-mac"))

        // New secrets are sealed under the first key only.
        let fresh = try await vault.seal(.password("new"), id: id)
        #expect(try await Vault(keyStore: Keys([mine])).reveal(fresh, id: id) == .password("new"))
        await #expect(throws: (any Error).self) { _ = try await Vault(keyStore: Keys([theirs])).reveal(fresh, id: id) }
    }

    @Test("With only the wrong key a secret does not open, and says so")
    func wrongKeyStillFails() async throws {
        let id = UUID()
        let sealed = try await Vault(keyStore: Keys([theirs])).seal(.password("x"), id: id)
        let vault = Vault(keyStore: Keys([mine]))
        try await vault.prepare()
        await #expect(throws: (any Error).self) { _ = try await vault.reveal(sealed, id: id) }
    }

    @Test("An existing key is never replaced by a new one at launch")
    func prepareKeepsExisting() async throws {
        let store = Keys([mine, theirs])
        try await Vault(keyStore: store).prepare()
        #expect(store.keys.count == 2)
    }

    @Test("The in-memory store reports its sharing")
    func sharingState() async throws {
        let store = InMemoryDataKeyStore()
        let vault = Vault(keyStore: store)
        #expect(try await !vault.keyIsSynchronized())
        try await vault.setKeySynchronized(true)
        #expect(try await vault.keyIsSynchronized())
        try await vault.setKeySynchronized(false)
        #expect(try await !vault.keyIsSynchronized())
    }
}
