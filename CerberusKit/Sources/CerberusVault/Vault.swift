import Foundation
import CryptoKit

/// Front door to credential storage.
///
/// An actor because the data key is cached in memory and must not be raced on.
///
/// The API deals only in ``VaultCrypto/Sealed`` values, never in SwiftData models:
/// `@Model` types are context-bound and not `Sendable`, so handing one to an actor
/// would be a data race. Mapping between a ``VaultItem`` and its sealed value is
/// the persistence layer's job — see ``VaultItem/sealed``.
public actor Vault {
    private let keyStore: any DataKeyStore
    private var cachedKey: SymmetricKey?
    /// Other keys the Keychain holds (see ``DataKeyStore/loadAllKeys()``): tried when the current one does not open
    /// something, never used to seal.
    private var alternateKeys: [SymmetricKey] = []

    public init(keyStore: any DataKeyStore = KeychainDataKeyStore.app) {
        self.keyStore = keyStore
    }

    // MARK: Data key

    private func dataKey() throws -> SymmetricKey {
        if let cachedKey { return cachedKey }
        let keys = try keyStore.loadAllKeys()
        guard let key = keys.first else { throw VaultError.dataKeyMissing }
        cachedKey = key
        alternateKeys = Array(keys.dropFirst())
        return key
    }

    /// Creates the device-only data key if this is a fresh install.
    public func prepare() throws {
        let existing = try keyStore.loadAllKeys()
        if let key = existing.first {
            cachedKey = key
            alternateKeys = Array(existing.dropFirst())
            return
        }
        let key = SymmetricKey(size: .bits256)
        try keyStore.storeKey(key, synchronizable: false)
        cachedKey = key
    }

    /// A key for sealing session recordings, derived from the data key so the data key
    /// itself never touches a log file, and so a log's key differs from every vault item's.
    public func sessionRecordingKey() throws -> SymmetricKey {
        Self.recordingKey(from: try dataKey())
    }

    private static func recordingKey(from master: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: master,
            salt: Data(),
            info: Data("cerberusssh.session-log.v1".utf8),
            outputByteCount: 32
        )
    }

    /// Destroys the data key and creates a fresh one. Every sealed secret becomes
    /// unreadable, so this is only for "erase all data" — and an exported backup,
    /// which does not depend on this key, still restores afterwards.
    public func eraseAndRecreateKey() throws {
        try keyStore.deleteKey()
        cachedKey = nil
        try prepare()
    }

    /// Promotes or demotes the data key when the user toggles vault sync.
    ///
    /// Ciphertext is identical in both modes, so this is never a migration.
    public func setVaultSyncEnabled(_ enabled: Bool) throws {
        try keyStore.setSynchronizable(enabled)
    }

    // MARK: Credentials

    /// Seals `payload` for the vault item identified by `id`.
    public func seal(_ payload: VaultPayload, id: UUID) throws -> VaultCrypto.Sealed {
        try VaultCrypto.seal(payload, id: id, using: dataKey())
    }

    public func reveal(_ sealed: VaultCrypto.Sealed, id: UUID) throws -> VaultPayload {
        let primary = try dataKey()
        do { return try VaultCrypto.unseal(sealed, id: id, using: primary) } catch {
            // A vault file that came from another Mac may be sealed under that Mac's key, which iCloud Keychain
            // delivered beside this one's. The first key that opens it is the right one.
            for key in alternateKeys {
                if let payload = try? VaultCrypto.unseal(sealed, id: id, using: key) { return payload }
            }
            throw error
        }
    }

    // MARK: Two keys

    /// Whether this Mac and iCloud Keychain hold two different keys (see ``VaultKeyMerge``).
    public func hasKeyConflict() throws -> Bool {
        let variants = try keyStore.loadKeyVariants()
        guard let shared = variants.shared, let local = variants.local else { return false }
        return shared.withUnsafeBytes { Data($0) } != local.withUnsafeBytes { Data($0) }
    }

    /// Everything sealed under either key, sealed under this Mac's own key instead. `nil` when it already is.
    func resealedUnderLocalKey(_ sealed: VaultCrypto.Sealed, id: UUID) throws -> VaultCrypto.Sealed? {
        guard let local = try keyStore.loadKeyVariants().local else { throw VaultError.dataKeyMissing }
        if (try? VaultCrypto.unseal(sealed, id: id, using: local)) != nil { return nil }
        let payload = try reveal(sealed, id: id)
        return try VaultCrypto.seal(payload, id: id, using: local)
    }

    /// The recording key (see ``sessionRecordingKey()``) of this Mac's own data key, and of the iCloud one if it is
    /// different, in that order.
    func recordingKeys() throws -> (local: SymmetricKey?, shared: SymmetricKey?) {
        let variants = try keyStore.loadKeyVariants()
        return (variants.local.map(Self.recordingKey(from:)), variants.shared.map(Self.recordingKey(from:)))
    }

    /// Every recording key a recording might have been written with: the current one first.
    public func sessionRecordingKeys() throws -> [SymmetricKey] {
        var keys = [try sessionRecordingKey()]
        for key in alternateKeys {
            let derived = Self.recordingKey(from: key)
            if !keys.contains(where: { $0.withUnsafeBytes { Data($0) } == derived.withUnsafeBytes { Data($0) } }) {
                keys.append(derived)
            }
        }
        return keys
    }

    /// Makes this Mac's own key the only one, removing the iCloud copy. Call only after everything sealed under the
    /// iCloud key was sealed under this Mac's.
    func discardSharedKey() throws {
        try keyStore.discardSharedKey()
        cachedKey = nil
        alternateKeys = []
        _ = try dataKey()
    }

    /// Whether the data key is kept in iCloud Keychain.
    public func keyIsSynchronized() throws -> Bool { try keyStore.keyIsSynchronizable() }

    /// Puts the data key in iCloud Keychain, or back on this Mac only. Nothing sealed changes: only where the key is kept.
    public func setKeySynchronized(_ synchronized: Bool) throws { try keyStore.setSynchronizable(synchronized) }

    // MARK: Keys

    /// Validates a key file and extracts the metadata stored alongside an `Identity`.
    ///
    /// Nonisolated because it touches no vault state — the key file is supplied by
    /// the caller and nothing is decrypted.
    public nonisolated func inspectPrivateKey(pem: String) throws -> OpenSSHKeyMetadata {
        try OpenSSHKeyParser.inspect(pem: pem)
    }

    /// Proves a key can actually be used: decodes it and, if encrypted, decrypts it
    /// with `passphrase`. Run at import so a wrong passphrase or unsupported key is
    /// caught when the user saves it, not at the first connection.
    ///
    /// bcrypt-pbkdf is deliberately slow, so this runs off the calling actor.
    public nonisolated func validatePrivateKey(pem: String, passphrase: String?) async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try OpenSSHKeyParser.parse(pem: pem, passphrase: passphrase)
        }.value
    }

    /// Everything about a key that is safe to keep, with the key actually decoded (and its
    /// passphrase checked) so the fingerprint is certain. A key in the old protected PEM form
    /// shows no fingerprint until then, which is why this exists beside ``inspectPrivateKey(pem:)``.
    public nonisolated func keyMetadata(pem: String, passphrase: String?) async throws -> OpenSSHKeyMetadata {
        try await Task.detached(priority: .userInitiated) {
            let parsed = try OpenSSHKeyParser.parse(pem: pem, passphrase: passphrase)
            let inspected = try? OpenSSHKeyParser.inspect(pem: pem)
            return OpenSSHKeyMetadata(
                algorithm: parsed.algorithm, isEncrypted: inspected?.isEncrypted ?? false,
                cipher: inspected?.cipher ?? "none", kdf: inspected?.kdf ?? "none", comment: parsed.comment,
                fingerprintSHA256: parsed.fingerprintSHA256, publicKeyBlob: parsed.publicKeyBlob
            )
        }.value
    }

    /// Unseals a credential and decodes its private key, ready for authentication.
    public func privateKey(
        from sealed: VaultCrypto.Sealed,
        id: UUID
    ) throws -> ParsedPrivateKey {
        let payload = try reveal(sealed, id: id)
        guard let pem = payload.privateKeyPEM, !pem.isEmpty else {
            throw VaultError.malformedKey("no private key stored on this identity")
        }
        return try OpenSSHKeyParser.parse(pem: pem, passphrase: payload.keyPassphrase)
    }
}
