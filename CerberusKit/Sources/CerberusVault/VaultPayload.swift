import Foundation
import CerberusModels

/// The plaintext contents of a ``VaultItem``.
///
/// This type only ever exists in memory, between an unseal and the point the SSH
/// engine consumes it. It deliberately has no `description`/`debugDescription`
/// conformance that could leak material into logs.
public struct VaultPayload: Codable, Sendable, Equatable {
    /// Password for password auth, or `nil` for key-only identities.
    public var password: String?
    /// The private key file exactly as the user supplied it, PEM armour included.
    public var privateKeyPEM: String?
    /// Passphrase protecting ``privateKeyPEM``, when that key is encrypted.
    public var keyPassphrase: String?

    public init(
        password: String? = nil,
        privateKeyPEM: String? = nil,
        keyPassphrase: String? = nil
    ) {
        self.password = password
        self.privateKeyPEM = privateKeyPEM
        self.keyPassphrase = keyPassphrase
    }

    public static func password(_ value: String) -> VaultPayload {
        VaultPayload(password: value)
    }

    public static func privateKey(_ pem: String, passphrase: String? = nil) -> VaultPayload {
        VaultPayload(privateKeyPEM: pem, keyPassphrase: passphrase)
    }

    public var isEmpty: Bool {
        (password?.isEmpty ?? true)
            && (privateKeyPEM?.isEmpty ?? true)
    }
}

extension VaultPayload: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "VaultPayload(redacted)" }
    public var debugDescription: String { "VaultPayload(redacted)" }
}
