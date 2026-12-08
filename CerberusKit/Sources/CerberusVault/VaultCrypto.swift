import Foundation
import CryptoKit
import CerberusModels

/// Envelope encryption for vault items.
///
/// Each credential is sealed with AES-256-GCM under the device data key. The
/// additional authenticated data binds the ciphertext to the item's identity and
/// key version, so a sealed blob cannot be transplanted onto a different
/// ``VaultItem`` to make an identity authenticate with someone else's credential.
public enum VaultCrypto {
    public static let currentKeyVersion = 1

    /// AAD is `id.uuidString` UTF-8 followed by the big-endian key version.
    static func additionalData(id: UUID, keyVersion: Int) -> Data {
        var data = Data(id.uuidString.utf8)
        var version = UInt32(truncatingIfNeeded: keyVersion).bigEndian
        withUnsafeBytes(of: &version) { data.append(contentsOf: $0) }
        return data
    }

    public struct Sealed: Sendable, Equatable {
        public var ciphertext: Data
        public var nonce: Data
        public var keyVersion: Int

        public init(ciphertext: Data, nonce: Data, keyVersion: Int) {
            self.ciphertext = ciphertext
            self.nonce = nonce
            self.keyVersion = keyVersion
        }
    }

    public static func seal(
        _ payload: VaultPayload,
        id: UUID,
        using key: SymmetricKey,
        keyVersion: Int = currentKeyVersion
    ) throws -> Sealed {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var plaintext: Data
        do {
            plaintext = try encoder.encode(payload)
        } catch {
            throw VaultError.sealFailed
        }
        defer { SecretWipe.wipe(&plaintext) }

        let nonce = AES.GCM.Nonce()
        do {
            let box = try AES.GCM.seal(
                plaintext,
                using: key,
                nonce: nonce,
                authenticating: additionalData(id: id, keyVersion: keyVersion)
            )
            // Normalise indices: `AES.GCM.SealedBox` members can be slices of an
            // internal buffer, and `Data` subscripting is absolute, so a naive
            // concatenation would produce a blob whose `startIndex` is not zero.
            var combined = Data(capacity: box.ciphertext.count + box.tag.count)
            combined.append(contentsOf: box.ciphertext)
            combined.append(contentsOf: box.tag)

            return Sealed(
                ciphertext: combined,
                nonce: Data(nonce),
                keyVersion: keyVersion
            )
        } catch {
            throw VaultError.sealFailed
        }
    }

    public static func unseal(
        _ sealed: Sealed,
        id: UUID,
        using key: SymmetricKey
    ) throws -> VaultPayload {
        guard sealed.keyVersion <= currentKeyVersion else {
            throw VaultError.unsupportedKeyVersion(sealed.keyVersion)
        }
        guard sealed.ciphertext.count >= 16 else { throw VaultError.corruptPayload }

        let tagStart = sealed.ciphertext.index(sealed.ciphertext.endIndex, offsetBy: -16)
        let body = sealed.ciphertext[..<tagStart]
        let tag = sealed.ciphertext[tagStart...]

        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: sealed.nonce),
                ciphertext: body,
                tag: tag
            )
            var plaintext = try AES.GCM.open(
                box,
                using: key,
                authenticating: additionalData(id: id, keyVersion: sealed.keyVersion)
            )
            defer { SecretWipe.wipe(&plaintext) }
            return try JSONDecoder().decode(VaultPayload.self, from: plaintext)
        } catch is DecodingError {
            throw VaultError.corruptPayload
        } catch {
            throw VaultError.unsealFailed
        }
    }
}

extension VaultItem {
    public var sealed: VaultCrypto.Sealed {
        .init(ciphertext: ciphertext, nonce: nonce, keyVersion: keyVersion)
    }

    public func apply(_ sealed: VaultCrypto.Sealed) {
        ciphertext = sealed.ciphertext
        nonce = sealed.nonce
        keyVersion = sealed.keyVersion
        updatedAt = Date()
    }
}
