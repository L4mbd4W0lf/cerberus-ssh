import Foundation
import SwiftData
import CerberusModels

public enum VaultKeyError: Error, LocalizedError, Equatable {
    case name(IdentityName.Problem)
    case publicKeyDoesNotMatch
    case inUse(identityNames: [String])

    public var errorDescription: String? {
        switch self {
        case .name(.empty): "Give the key a name."
        case .name(.taken(let other)): "Another key is already called “\(other)”. Names must be unique."
        case .publicKeyDoesNotMatch: "The public key file belongs to a different private key."
        case .inUse(let names): "In use by \(names.joined(separator: ", ")). Point those identities at another key first."
        }
    }
}

/// Adds, renames and removes the SSH keys kept in the vault. The private half
/// is sealed like any other secret; the model keeps only what is safe to show.
@MainActor
public enum VaultKeyService {
    /// Why `name` can't be used for a key, or `nil`.
    public static func nameProblem(_ name: String, excluding: UUID? = nil, in context: ModelContext) -> IdentityName.Problem? {
        let keys = context.fetchLogged(FetchDescriptor<VaultKey>())
        return IdentityName.problem(with: name, among: keys.map { (id: $0.id, name: $0.name) }, excluding: excluding)
    }

    /// Imports an existing key. `publicKeyText`, when given (the contents of the `.pub`
    /// file), must belong to the private key.
    @discardableResult
    public static func importKey(
        name: String,
        privateKeyPEM: String,
        passphrase: String?,
        publicKeyText: String?,
        context: ModelContext,
        vault: Vault
    ) async throws -> VaultKey {
        if let problem = nameProblem(name, in: context) { throw VaultKeyError.name(problem) }

        // Decodes the key, which proves it can be used (and the passphrase is right) now, not
        // at first connect, and gives a fingerprint even for a key protected the old way.
        let metadata = try await vault.keyMetadata(pem: privateKeyPEM, passphrase: passphrase)

        var comment = metadata.comment
        if let publicKeyText, !publicKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = try OpenSSHPublicKey.parse(publicKeyText)
            guard parsed.blob == metadata.publicKeyBlob else { throw VaultKeyError.publicKeyDoesNotMatch }
            comment = parsed.comment ?? comment
        }

        let payload = VaultPayload.privateKey(
            privateKeyPEM, passphrase: (passphrase?.isEmpty ?? true) ? nil : passphrase
        )
        let item = try await VaultItemBridge.makeItem(for: payload, using: vault)
        context.insert(item)

        let key = VaultKey(
            name: IdentityName.trimmed(name),
            algorithm: metadata.algorithm,
            fingerprintSHA256: metadata.fingerprintSHA256,
            publicKeyLine: OpenSSHPublicKey.line(algorithm: metadata.algorithm, blob: metadata.publicKeyBlob, comment: comment),
            isEncrypted: metadata.isEncrypted,
            origin: .imported,
            vaultItemID: item.id
        )
        context.insert(key)
        try context.save()
        return key
    }

    /// Generates a new key straight into the vault. The private key never exists as a file. With a `passphrase` the
    /// stored file is protected by it (as `ssh-keygen -N` would), which matters when the key is exported; `remember`
    /// keeps it in the vault too, so connecting needs no prompt.
    @discardableResult
    public static func generateKey(
        name: String,
        algorithm: SSHKeyAlgorithm,
        comment: String,
        passphrase: String? = nil,
        remember: Bool = true,
        context: ModelContext,
        vault: Vault
    ) async throws -> VaultKey {
        if let problem = nameProblem(name, in: context) { throw VaultKeyError.name(problem) }
        let passphrase = (passphrase?.isEmpty ?? true) ? nil : passphrase

        // RSA keys can take seconds to make, and a passphrase adds a slow key derivation: not on the main actor.
        let generated = try await Task.detached(priority: .userInitiated) {
            var key = try SSHKeyGenerator.generate(algorithm, comment: comment)
            if let passphrase {
                key.privateKeyPEM = try OpenSSHKeyRewrapper.rewrap(pem: key.privateKeyPEM, oldPassphrase: nil, newPassphrase: passphrase)
            }
            return key
        }.value
        let item = try await VaultItemBridge.makeItem(
            for: .privateKey(generated.privateKeyPEM, passphrase: remember ? passphrase : nil), using: vault)
        context.insert(item)

        let key = VaultKey(
            name: IdentityName.trimmed(name),
            algorithm: generated.algorithm,
            fingerprintSHA256: generated.fingerprintSHA256,
            publicKeyLine: generated.publicKeyLine,
            isEncrypted: passphrase != nil,
            origin: .generated,
            vaultItemID: item.id
        )
        context.insert(key)
        try context.save()
        return key
    }

    public static func rename(_ key: VaultKey, to name: String, context: ModelContext) throws {
        if let problem = nameProblem(name, excluding: key.id, in: context) { throw VaultKeyError.name(problem) }
        key.name = IdentityName.trimmed(name)
        try context.save()
    }

    private static func item(of key: VaultKey, in context: ModelContext) throws -> VaultItem {
        guard let itemID = key.vaultItemID else { throw VaultError.malformedKey("no private key stored for this key") }
        var descriptor = FetchDescriptor<VaultItem>(predicate: #Predicate { $0.id == itemID })
        descriptor.fetchLimit = 1
        guard let item = try context.fetch(descriptor).first else { throw VaultError.malformedKey("no private key stored for this key") }
        return item
    }

    /// The private key as the OpenSSH file the vault holds (still protected by its passphrase, if it has one), for
    /// writing out. Callers put the biometric gate in front of this.
    public static func exportPrivateKey(_ key: VaultKey, context: ModelContext, vault: Vault) async throws -> String {
        let payload = try await VaultItemBridge.reveal(try item(of: key, in: context), using: vault)
        guard let pem = payload.privateKeyPEM, !pem.isEmpty else { throw VaultError.malformedKey("no private key stored for this key") }
        return pem
    }

    /// Whether the vault remembers the key's passphrase, so changing it needs no old one typed.
    public static func remembersPassphrase(_ key: VaultKey, context: ModelContext, vault: Vault) async -> Bool {
        guard key.isEncrypted, let item = try? item(of: key, in: context),
              let payload = try? await VaultItemBridge.reveal(item, using: vault) else { return false }
        return !(payload.keyPassphrase?.isEmpty ?? true)
    }

    /// Puts `newPassphrase` on the key (none when empty), as `ssh-keygen -p` would, and keeps the sealed copy and
    /// what identities show in step. `oldPassphrase` is only needed when the key is protected and the vault does
    /// not remember the passphrase. `remember` keeps the new one in the vault so connecting needs no prompt.
    public static func changePassphrase(
        of key: VaultKey, from oldPassphrase: String?, to newPassphrase: String?, remember: Bool,
        context: ModelContext, vault: Vault
    ) async throws {
        let stored = try item(of: key, in: context)
        let payload = try await VaultItemBridge.reveal(stored, using: vault)
        guard let pem = payload.privateKeyPEM, !pem.isEmpty else { throw VaultError.malformedKey("no private key stored for this key") }
        let old = (oldPassphrase?.isEmpty ?? true) ? payload.keyPassphrase : oldPassphrase
        let new = (newPassphrase?.isEmpty ?? true) ? nil : newPassphrase

        // bcrypt-pbkdf is slow on purpose, twice here.
        let rewrapped = try await Task.detached(priority: .userInitiated) {
            try OpenSSHKeyRewrapper.rewrap(pem: pem, oldPassphrase: old, newPassphrase: new)
        }.value

        try await VaultItemBridge.update(stored, to: .privateKey(rewrapped, passphrase: remember ? new : nil), using: vault)
        key.isEncrypted = new != nil
        for identity in identities(using: key, in: context) { identity.keyIsEncrypted = key.isEncrypted }
        try context.save()
    }

    /// Identities that sign in with `key`.
    public static func identities(using key: VaultKey, in context: ModelContext) -> [Identity] {
        let id: UUID? = key.id
        let all = context.fetchLogged(FetchDescriptor<Identity>())
        return all.filter { $0.vaultKeyID == id }
    }

    /// Removes the key and its sealed private half. Refused while an identity uses it,
    /// because that would leave the identity with nothing to sign in with.
    public static func delete(_ key: VaultKey, context: ModelContext) throws {
        let users = identities(using: key, in: context)
        guard users.isEmpty else { throw VaultKeyError.inUse(identityNames: users.map(\.name).sorted()) }
        if let itemID = key.vaultItemID {
            var descriptor = FetchDescriptor<VaultItem>(predicate: #Predicate { $0.id == itemID })
            descriptor.fetchLimit = 1
            if let item = try context.fetch(descriptor).first { context.delete(item) }
        }
        context.delete(key)
        try context.save()
    }

    /// Points `identity` at `key`, dropping any private key it carried of its own.
    public static func assign(_ key: VaultKey, to identity: Identity, context: ModelContext) throws {
        if let itemID = identity.vaultItemID {
            var descriptor = FetchDescriptor<VaultItem>(predicate: #Predicate { $0.id == itemID })
            descriptor.fetchLimit = 1
            if let item = try context.fetch(descriptor).first { context.delete(item) }
            identity.vaultItemID = nil
        }
        identity.kind = .privateKey
        identity.vaultKeyID = key.id
        identity.keyAlgorithm = key.algorithm
        identity.keyIsEncrypted = key.isEncrypted
        identity.publicKeyFingerprint = key.fingerprintSHA256
    }
}
