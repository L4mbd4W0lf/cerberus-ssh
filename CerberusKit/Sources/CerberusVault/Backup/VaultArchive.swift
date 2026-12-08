import Foundation
import CryptoKit
import CommonCrypto

/// Why a `.cerberusvault` file could not be read.
public enum VaultArchiveError: Error, Equatable, CustomStringConvertible {
    case notAnArchive
    case truncated
    case unsupportedVersion(UInt8)
    case unsupportedKDF(UInt8)
    case iterationsOutOfRange(UInt32)
    case wrongPassphraseOrCorrupt
    /// The passphrase was right (the file authenticated) but what is inside cannot be read by this version.
    case unreadableContents
    case emptyPassphrase

    public var description: String {
        switch self {
        case .notAnArchive:
            "This is not a CerberusSSH backup file."
        case .truncated:
            "The backup file is incomplete."
        case .unsupportedVersion(let version):
            "This backup uses format version \(version), which this version of CerberusSSH can't read. Update the app and try again."
        case .unsupportedKDF(let id):
            "This backup uses an unknown key-derivation scheme (\(id))."
        case .iterationsOutOfRange(let count):
            "This backup declares an unsafe key-derivation cost (\(count) iterations) and was refused."
        case .wrongPassphraseOrCorrupt:
            "The passphrase is wrong, or the file is damaged. Nothing was changed."
        case .unreadableContents:
            "The passphrase is right, but this version of CerberusSSH can't read what is inside: the backup may have been made by a newer version (try updating the app) or be damaged. Nothing was changed."
        case .emptyPassphrase:
            "A passphrase is required."
        }
    }
}

/// The `.cerberusvault` container.
///
/// ```
/// "CRBV" | version u8 | kdf u8 | iterations u32be | salt[32] | nonce[12] | ciphertext | tag[16]
/// ```
///
/// The key comes from PBKDF2-HMAC-SHA256 over the user's passphrase and the random
/// salt; the vault data key is deliberately not involved, so a backup restores on a
/// Mac that has never seen this Keychain. The entire header is the AES-GCM
/// additional authenticated data, so altering the iteration count, salt or version
/// invalidates the file rather than quietly weakening it.
public enum VaultArchive {
    public static let formatVersion: UInt8 = 1
    public static let pbkdf2SHA256: UInt8 = 1
    /// At least 600,000 iterations.
    public static let defaultIterations: UInt32 = 600_000
    /// A file may not ask for more than this; it would be a denial-of-service lever.
    public static let maximumIterations: UInt32 = 20_000_000

    private static let magic = Array("CRBV".utf8)
    private static let saltLength = 32
    private static let nonceLength = 12
    private static let tagLength = 16
    private static let headerLength = 4 + 1 + 1 + 4 + saltLength + nonceLength

    // MARK: Seal

    public static func seal(
        _ plaintext: Data,
        passphrase: String,
        iterations: UInt32 = defaultIterations
    ) throws -> Data {
        guard !passphrase.isEmpty else { throw VaultArchiveError.emptyPassphrase }

        var salt = [UInt8](repeating: 0, count: saltLength)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else {
            throw VaultError.sealFailed
        }
        let nonce = AES.GCM.Nonce()

        var header = Data(magic)
        header.append(formatVersion)
        header.append(pbkdf2SHA256)
        header.append(contentsOf: iterations.bigEndianBytes)
        header.append(contentsOf: salt)
        header.append(contentsOf: Data(nonce))

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: header)

        var file = header
        file.append(box.ciphertext)
        file.append(box.tag)
        return file
    }

    // MARK: Open

    public struct Header: Equatable, Sendable {
        public var version: UInt8
        public var kdf: UInt8
        public var iterations: UInt32
    }

    /// Reads and validates the header without needing the passphrase, so an
    /// unsupported file is rejected with a clear message before anything is derived.
    public static func inspectHeader(_ file: Data, minimumIterations: UInt32 = defaultIterations) throws -> Header {
        let bytes = [UInt8](file)
        guard bytes.count >= 4, Array(bytes[0..<4]) == magic else { throw VaultArchiveError.notAnArchive }
        guard bytes.count >= headerLength + tagLength else { throw VaultArchiveError.truncated }

        let version = bytes[4]
        guard version <= formatVersion, version >= 1 else { throw VaultArchiveError.unsupportedVersion(version) }
        let kdf = bytes[5]
        guard kdf == pbkdf2SHA256 else { throw VaultArchiveError.unsupportedKDF(kdf) }
        let iterations = bytes[6..<10].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard iterations >= minimumIterations, iterations <= maximumIterations else {
            throw VaultArchiveError.iterationsOutOfRange(iterations)
        }
        return Header(version: version, kdf: kdf, iterations: iterations)
    }

    /// Verifies the authentication tag and returns the plaintext. Nothing is
    /// returned, and so nothing can be applied, unless the whole file is intact.
    public static func open(
        _ file: Data,
        passphrase: String,
        minimumIterations: UInt32 = defaultIterations
    ) throws -> Data {
        guard !passphrase.isEmpty else { throw VaultArchiveError.emptyPassphrase }
        let header = try inspectHeader(file, minimumIterations: minimumIterations)

        let bytes = [UInt8](file)
        let salt = Array(bytes[10..<(10 + saltLength)])
        let nonceBytes = Array(bytes[(10 + saltLength)..<headerLength])
        let headerData = Data(bytes[0..<headerLength])
        let ciphertext = Data(bytes[headerLength..<(bytes.count - tagLength)])
        let tag = Data(bytes[(bytes.count - tagLength)...])

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: header.iterations)
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: nonceBytes), ciphertext: ciphertext, tag: tag
            )
            return try AES.GCM.open(box, using: key, authenticating: headerData)
        } catch {
            throw VaultArchiveError.wrongPassphraseOrCorrupt
        }
    }

    // MARK: KDF

    static func deriveKey(passphrase: String, salt: [UInt8], iterations: UInt32) throws -> SymmetricKey {
        var derived = [UInt8](repeating: 0, count: 32)
        let password = Array(passphrase.utf8)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            password.map { Int8(bitPattern: $0) }, password.count,
            salt, salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            iterations,
            &derived, derived.count
        )
        guard status == kCCSuccess else { throw VaultError.sealFailed }
        return SymmetricKey(data: derived)
    }
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] {
        [UInt8(truncatingIfNeeded: self >> 24), UInt8(truncatingIfNeeded: self >> 16),
         UInt8(truncatingIfNeeded: self >> 8), UInt8(truncatingIfNeeded: self)]
    }
}
