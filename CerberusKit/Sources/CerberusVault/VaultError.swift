import Foundation
import CryptoKit

/// Errors raised by the vault layer.
public enum VaultError: Error, Equatable, CustomStringConvertible {
    case keychainFailure(OSStatus)
    case dataKeyMissing
    /// This Mac and iCloud Keychain hold two different vault keys; changing where one is kept would overwrite the other.
    case dataKeyConflict
    /// Something sealed opens under neither of the two vault keys, so merging them would lose it for good.
    case unreadableUnderEitherKey(String)
    case sealFailed
    case unsealFailed
    case corruptPayload
    case unsupportedKeyVersion(Int)
    case unsupportedKeyFormat(String)
    case malformedKey(String)
    case passphraseRequired
    case incorrectPassphrase
    case unsupportedCipher(String)
    case unsupportedKDF(String)

    public var description: String {
        switch self {
        case .keychainFailure(let status):
            "Keychain operation failed (OSStatus \(status))."
        case .dataKeyConflict:
            "This Mac and iCloud Keychain hold two different vault keys. Nothing was changed, so everything sealed under either still opens."
        case .unreadableUnderEitherKey(let what):
            "\(what) can't be opened with either vault key, so the keys were not merged. Nothing was changed."
        case .dataKeyMissing:
            "No vault data key is present on this device."
        case .sealFailed:
            "Could not encrypt the credential."
        case .unsealFailed:
            "Could not decrypt the credential. It may belong to a different vault key."
        case .corruptPayload:
            "The stored credential is not readable."
        case .unsupportedKeyVersion(let version):
            "Vault key version \(version) is newer than this app understands."
        case .unsupportedKeyFormat(let detail):
            "Unsupported key format: \(detail)."
        case .malformedKey(let detail):
            "The private key could not be parsed: \(detail)."
        case .passphraseRequired:
            "This private key is encrypted and needs a passphrase."
        case .incorrectPassphrase:
            "The passphrase did not decrypt the private key."
        case .unsupportedCipher(let name):
            "Unsupported private-key cipher '\(name)'."
        case .unsupportedKDF(let name):
            "Unsupported private-key KDF '\(name)'."
        }
    }
}
