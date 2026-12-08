import Foundation

/// Best-effort zeroing of secret bytes once they have been used.
///
/// This covers buffers the vault owns: decrypted plaintext, derived keys and the
/// passphrase bytes handed to the Keychain. It cannot reach a Swift `String`, whose
/// storage is shared and copied freely, so a password or PEM that has been decoded
/// into a `VaultPayload` lives until the system reuses that memory. `memset_s` is used
/// because, unlike a plain loop, the compiler may not optimise it away.
public enum SecretWipe {
    /// Overwrites the bytes with zeros and keeps the length.
    public static func zero(_ data: inout Data) {
        data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            _ = memset_s(base, buffer.count, 0, buffer.count)
        }
    }

    /// Overwrites the bytes with zeros, then empties the value.
    public static func wipe(_ data: inout Data) {
        zero(&data)
        data.removeAll(keepingCapacity: false)
    }

    public static func zero(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            _ = memset_s(base, buffer.count, 0, buffer.count)
        }
    }
}
