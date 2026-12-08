import Foundation
import CerberusModels

/// Maps between the persisted ``VaultItem`` and the `Sendable` sealed value the
/// ``Vault`` actor works with.
///
/// Main-actor isolated because SwiftData models belong to their model context.
@MainActor
public enum VaultItemBridge {
    /// Seals `payload` and returns a new, unsaved ``VaultItem``.
    public static func makeItem(
        for payload: VaultPayload,
        id: UUID = UUID(),
        using vault: Vault
    ) async throws -> VaultItem {
        let sealed = try await vault.seal(payload, id: id)
        return VaultItem(
            id: id,
            ciphertext: sealed.ciphertext,
            nonce: sealed.nonce,
            keyVersion: sealed.keyVersion
        )
    }

    /// Re-seals `item` with new contents, keeping its identity.
    public static func update(
        _ item: VaultItem,
        to payload: VaultPayload,
        using vault: Vault
    ) async throws {
        let sealed = try await vault.seal(payload, id: item.id)
        item.apply(sealed)
    }

    public static func reveal(_ item: VaultItem, using vault: Vault) async throws -> VaultPayload {
        try await vault.reveal(item.sealed, id: item.id)
    }

    public static func privateKey(
        from item: VaultItem,
        using vault: Vault
    ) async throws -> ParsedPrivateKey {
        try await vault.privateKey(from: item.sealed, id: item.id)
    }
}
