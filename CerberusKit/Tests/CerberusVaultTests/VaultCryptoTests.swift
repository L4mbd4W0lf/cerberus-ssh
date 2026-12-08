import Testing
import Foundation
import CryptoKit
@testable import CerberusVault

@Suite("Vault envelope encryption")
struct VaultCryptoTests {
    let key = SymmetricKey(size: .bits256)

    @Test("A sealed payload round-trips")
    func roundTrip() throws {
        let id = UUID()
        let payload = VaultPayload(
            password: "correct horse battery staple",
            privateKeyPEM: KeyFixtures.ed25519Private,
            keyPassphrase: "hunter2"
        )

        let sealed = try VaultCrypto.seal(payload, id: id, using: key)
        let recovered = try VaultCrypto.unseal(sealed, id: id, using: key)

        #expect(recovered == payload)
    }

    @Test("Ciphertext is bound to the item it was sealed for")
    func additionalDataBindsIdentity() throws {
        let sealed = try VaultCrypto.seal(.password("s3cret"), id: UUID(), using: key)

        // Transplanting the blob onto a different VaultItem must not decrypt.
        #expect(throws: VaultError.unsealFailed) {
            _ = try VaultCrypto.unseal(sealed, id: UUID(), using: key)
        }
    }

    @Test("Ciphertext is bound to the key version")
    func additionalDataBindsKeyVersion() throws {
        let id = UUID()
        var sealed = try VaultCrypto.seal(.password("s3cret"), id: id, using: key)
        sealed.keyVersion = 0

        #expect(throws: VaultError.unsealFailed) {
            _ = try VaultCrypto.unseal(sealed, id: id, using: key)
        }
    }

    @Test("A tampered byte is detected")
    func tamperDetection() throws {
        let id = UUID()
        var sealed = try VaultCrypto.seal(.password("s3cret"), id: id, using: key)
        sealed.ciphertext[0] ^= 0xFF

        #expect(throws: VaultError.unsealFailed) {
            _ = try VaultCrypto.unseal(sealed, id: id, using: key)
        }
    }

    @Test("A different data key cannot read the payload")
    func wrongKey() throws {
        let id = UUID()
        let sealed = try VaultCrypto.seal(.password("s3cret"), id: id, using: key)

        #expect(throws: VaultError.unsealFailed) {
            _ = try VaultCrypto.unseal(sealed, id: id, using: SymmetricKey(size: .bits256))
        }
    }

    @Test("Key versions from the future are rejected rather than misread")
    func futureKeyVersion() throws {
        let id = UUID()
        var sealed = try VaultCrypto.seal(.password("s3cret"), id: id, using: key)
        sealed.keyVersion = VaultCrypto.currentKeyVersion + 1

        #expect(throws: VaultError.unsupportedKeyVersion(VaultCrypto.currentKeyVersion + 1)) {
            _ = try VaultCrypto.unseal(sealed, id: id, using: key)
        }
    }

    @Test("Truncated ciphertext is reported as corrupt, not as a wrong key")
    func truncatedCiphertext() throws {
        let id = UUID()
        var sealed = try VaultCrypto.seal(.password("s3cret"), id: id, using: key)
        sealed.ciphertext = sealed.ciphertext.prefix(8)

        #expect(throws: VaultError.corruptPayload) {
            _ = try VaultCrypto.unseal(sealed, id: id, using: key)
        }
    }

    @Test("Payload descriptions never leak secrets")
    func redactedDescription() {
        let payload = VaultPayload(password: "super-secret-value")
        #expect(!"\(payload)".contains("super-secret-value"))
        #expect(!String(reflecting: payload).contains("super-secret-value"))
    }
}

@Suite("Vault facade")
struct VaultTests {
    @Test("Credentials seal on creation and reveal on demand")
    func sealAndReveal() async throws {
        let store = InMemoryDataKeyStore()
        let vault = Vault(keyStore: store)
        try await vault.prepare()

        let id = UUID()
        let sealed = try await vault.seal(.password("p@ss"), id: id)
        #expect(sealed.ciphertext.isEmpty == false)
        #expect(!String(decoding: sealed.ciphertext, as: UTF8.self).contains("p@ss"))

        let revealed = try await vault.reveal(sealed, id: id)
        #expect(revealed.password == "p@ss")
    }

    @Test("Re-sealing the same item produces a fresh nonce")
    func reseal() async throws {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()

        let id = UUID()
        let first = try await vault.seal(.password("old"), id: id)
        let second = try await vault.seal(.password("new"), id: id)

        #expect(first.nonce != second.nonce)
        #expect(try await vault.reveal(second, id: id).password == "new")
    }

    @Test("A fresh install creates a device-only data key")
    func prepareCreatesDeviceOnlyKey() async throws {
        let store = InMemoryDataKeyStore(key: nil)
        let vault = Vault(keyStore: store)
        try await vault.prepare()

        #expect(try store.loadKey() != nil)
        #expect(store.isSynchronizable == false)
    }

    @Test("Enabling vault sync promotes the key without touching ciphertext")
    func toggleSyncIsNotAMigration() async throws {
        let store = InMemoryDataKeyStore()
        let vault = Vault(keyStore: store)
        try await vault.prepare()

        let id = UUID()
        let sealed = try await vault.seal(.password("p@ss"), id: id)
        let before = sealed.ciphertext

        try await vault.setVaultSyncEnabled(true)
        #expect(store.isSynchronizable)
        #expect(sealed.ciphertext == before)
        #expect(try await vault.reveal(sealed, id: id).password == "p@ss")

        try await vault.setVaultSyncEnabled(false)
        #expect(store.isSynchronizable == false)
        #expect(try await vault.reveal(sealed, id: id).password == "p@ss")
    }

    @Test("Sealing without a data key fails loudly")
    func missingDataKey() async throws {
        let vault = Vault(keyStore: InMemoryDataKeyStore(key: nil))
        await #expect(throws: VaultError.dataKeyMissing) {
            _ = try await vault.seal(.password("x"), id: UUID())
        }
    }

    @Test("A private key stored in the vault comes back parsed")
    func privateKeyRoundTrip() async throws {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()

        let id = UUID()
        let sealed = try await vault.seal(.privateKey(KeyFixtures.ed25519Private), id: id)
        let parsed = try await vault.privateKey(from: sealed, id: id)

        #expect(parsed.fingerprintSHA256 == KeyFixtures.ed25519Fingerprint)
    }

    @Test("An identity with no key material reports that clearly")
    func noKeyMaterial() async throws {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()

        let id = UUID()
        let sealed = try await vault.seal(.password("p@ss"), id: id)
        await #expect(throws: VaultError.self) {
            _ = try await vault.privateKey(from: sealed, id: id)
        }
    }
}

@Suite("Vault key reset")
struct VaultKeyResetTests {
    @Test("Erasing the key makes old secrets unreadable and new ones work")
    func eraseAndRecreate() async throws {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        let id = UUID()
        let old = try await vault.seal(.password("old"), id: id)
        #expect(try await vault.reveal(old, id: id).password == "old")

        try await vault.eraseAndRecreateKey()

        await #expect(throws: VaultError.self) { _ = try await vault.reveal(old, id: id) }
        let fresh = try await vault.seal(.password("new"), id: id)
        #expect(try await vault.reveal(fresh, id: id).password == "new")
    }
}
