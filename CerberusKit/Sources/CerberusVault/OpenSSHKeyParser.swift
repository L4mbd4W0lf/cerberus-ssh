import Foundation
import CryptoKit
import _CryptoExtras
import NIOSSH

/// What can be learned about a key file without the passphrase.
public struct OpenSSHKeyMetadata: Sendable, Equatable {
    public var algorithm: String
    public var isEncrypted: Bool
    public var cipher: String
    public var kdf: String
    public var comment: String?
    /// Fingerprint of the embedded public key — always readable, even when encrypted.
    public var fingerprintSHA256: String
    public var publicKeyBlob: Data
}

/// A fully decoded private key, ready to authenticate with.
public struct ParsedPrivateKey: @unchecked Sendable {
    public var nioKey: NIOSSHPrivateKey
    public var algorithm: String
    public var comment: String?
    public var publicKeyBlob: Data
    public var fingerprintSHA256: String
}

/// Parser for `-----BEGIN OPENSSH PRIVATE KEY-----` files.
///
/// `swift-nio-ssh` only accepts CryptoKit key objects, so the OpenSSH container has
/// to be decoded here. Supported algorithms mirror what NIOSSH can actually sign
/// with: Ed25519 and ECDSA over P-256/P-384/P-521.
public enum OpenSSHKeyParser {
    static let magic = Array("openssh-key-v1\0".utf8)
    static let beginMarker = "-----BEGIN OPENSSH PRIVATE KEY-----"
    static let endMarker = "-----END OPENSSH PRIVATE KEY-----"

    // MARK: Entry points

    /// Reads algorithm, encryption status and fingerprint without decrypting.
    public static func inspect(pem: String) throws -> OpenSSHKeyMetadata {
        // An RSA key in the older PEM form, which has no container.
        if LegacyRSAPEM.isEncrypted(pem) {
            // Nothing about the key is readable without the passphrase, not even its fingerprint.
            return OpenSSHKeyMetadata(
                algorithm: "ssh-rsa", isEncrypted: true, cipher: LegacyRSAPEM.cipherName(pem) ?? "unknown", kdf: "md5",
                comment: nil, fingerprintSHA256: "", publicKeyBlob: Data()
            )
        }
        if let rsa = try LegacyRSAPEM.components(in: pem) {
            guard rsa.bitCount >= RSAComponents.minimumBits else {
                throw VaultError.unsupportedKeyFormat("This RSA key is only \(rsa.bitCount) bits, which is too weak to use.")
            }
            let blob = rsa.publicKeyBlob
            return OpenSSHKeyMetadata(
                algorithm: "ssh-rsa", isEncrypted: false, cipher: "none", kdf: "none", comment: nil,
                fingerprintSHA256: SSHFingerprint.sha256(ofPublicKeyBlob: blob), publicKeyBlob: blob
            )
        }
        let container = try decodeContainer(pem: pem)
        var publicReader = SSHWireReader(container.publicKeyBlob)
        let algorithm = try publicReader.readStringUTF8()
        try requireSupported(algorithm: algorithm)

        var comment: String?
        if !container.isEncrypted {
            comment = try? decodePrivateSection(container.privateSection, wasEncrypted: false).comment
        }

        return OpenSSHKeyMetadata(
            algorithm: algorithm,
            isEncrypted: container.isEncrypted,
            cipher: container.cipherName,
            kdf: container.kdfName,
            comment: comment,
            fingerprintSHA256: SSHFingerprint.sha256(ofPublicKeyBlob: container.publicKeyBlob),
            publicKeyBlob: container.publicKeyBlob
        )
    }

    static let supportedAlgorithms: Set<String> = [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa",
    ]

    /// Fails at import time, not at connect time, for keys NIOSSH cannot sign with.
    static func requireSupported(algorithm: String) throws {
        guard !supportedAlgorithms.contains(algorithm) else { return }
        if algorithm.hasPrefix("rsa-sha2") || algorithm.hasSuffix("cert-v01@openssh.com") {
            throw VaultError.unsupportedKeyFormat("\(algorithm) is not a plain key. Use the key file itself, not a certificate.")
        }
        throw VaultError.unsupportedKeyFormat(algorithm)
    }

    /// Decodes a key into something NIOSSH can sign with.
    public static func parse(pem: String, passphrase: String? = nil) throws -> ParsedPrivateKey {
        if let rsa = try LegacyRSAPEM.components(in: pem, passphrase: passphrase) {
            let blob = rsa.publicKeyBlob
            return ParsedPrivateKey(
                nioKey: try rsa.makeKey(), algorithm: "ssh-rsa", comment: nil, publicKeyBlob: blob,
                fingerprintSHA256: SSHFingerprint.sha256(ofPublicKeyBlob: blob)
            )
        }
        let container = try decodeContainer(pem: pem)

        var privateSection: Data
        if container.isEncrypted {
            guard let passphrase, !passphrase.isEmpty else { throw VaultError.passphraseRequired }
            privateSection = try OpenSSHKeyCipher.decrypt(
                section: container.privateSection,
                cipherName: container.cipherName,
                kdfName: container.kdfName,
                kdfOptions: container.kdfOptions,
                passphrase: passphrase
            )
        } else {
            privateSection = container.privateSection
        }

        // The decrypted section holds the raw private key; the decoded key owns what it needs.
        defer { if container.isEncrypted { SecretWipe.wipe(&privateSection) } }
        let decoded = try decodePrivateSection(privateSection, wasEncrypted: container.isEncrypted)
        guard decoded.publicKeyBlob == container.publicKeyBlob else {
            throw VaultError.malformedKey("public and private sections disagree")
        }

        return ParsedPrivateKey(
            nioKey: decoded.key,
            algorithm: decoded.algorithm,
            comment: decoded.comment,
            publicKeyBlob: decoded.publicKeyBlob,
            fingerprintSHA256: SSHFingerprint.sha256(ofPublicKeyBlob: decoded.publicKeyBlob)
        )
    }

    // MARK: Container

    struct Container {
        var cipherName: String
        var kdfName: String
        var kdfOptions: Data
        var publicKeyBlob: Data
        var privateSection: Data

        var isEncrypted: Bool { cipherName != "none" || kdfName != "none" }
    }

    static func decodeContainer(pem: String) throws -> Container {
        let body = try stripArmour(pem)
        var reader = SSHWireReader(body)

        let magicBytes = try reader.readBytes(magic.count)
        guard magicBytes == magic else {
            throw VaultError.malformedKey("missing openssh-key-v1 magic")
        }

        let cipherName = try reader.readStringUTF8()
        let kdfName = try reader.readStringUTF8()
        let kdfOptions = try reader.readString()

        let keyCount = try reader.readUInt32()
        guard keyCount == 1 else {
            throw VaultError.unsupportedKeyFormat("key file contains \(keyCount) keys")
        }

        let publicKeyBlob = try reader.readString()
        let privateSection = try reader.readString()

        return Container(
            cipherName: cipherName,
            kdfName: kdfName,
            kdfOptions: kdfOptions,
            publicKeyBlob: publicKeyBlob,
            privateSection: privateSection
        )
    }

    static func stripArmour(_ pem: String) throws -> Data {
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)

        guard trimmed.contains(beginMarker) else {
            if trimmed.contains("BEGIN RSA PRIVATE KEY")
                || trimmed.contains("BEGIN PRIVATE KEY")
                || trimmed.contains("BEGIN ENCRYPTED PRIVATE KEY") {
                throw VaultError.unsupportedKeyFormat(
                    "PEM/PKCS#8 keys are not supported. Convert with: ssh-keygen -p -m RFC4716 -f <key>"
                )
            }
            throw VaultError.unsupportedKeyFormat("not an OpenSSH private key")
        }
        guard trimmed.contains(endMarker) else {
            throw VaultError.malformedKey("missing end marker")
        }

        let base64 = trimmed
            .components(separatedBy: .newlines)
            .filter { line in
                let line = line.trimmingCharacters(in: .whitespaces)
                return !line.isEmpty && !line.hasPrefix("-----")
            }
            .joined()

        guard let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else {
            throw VaultError.malformedKey("key body is not valid base64")
        }
        return data
    }

    // MARK: Private section

    struct DecodedKey {
        var key: NIOSSHPrivateKey
        var algorithm: String
        var comment: String?
        var publicKeyBlob: Data
        /// Bytes up to the end of the comment: what follows is padding.
        var bodyLength = 0
    }

    /// - Parameter wasEncrypted: a check-byte mismatch means a wrong passphrase only when
    ///   the section was actually decrypted; otherwise the file is simply damaged.
    static func decodePrivateSection(_ section: Data, wasEncrypted: Bool) throws -> DecodedKey {
        var reader = SSHWireReader(section)
        let check1 = try reader.readUInt32()
        let check2 = try reader.readUInt32()
        guard check1 == check2 else {
            throw wasEncrypted
                ? VaultError.incorrectPassphrase
                : VaultError.malformedKey("check bytes do not match; the key file is damaged")
        }

        let algorithm = try reader.readStringUTF8()

        let key: NIOSSHPrivateKey
        var publicBlob = SSHWireWriter()
        publicBlob.writeString(algorithm)

        switch algorithm {
        case "ssh-ed25519":
            let publicKey = try reader.readString()
            let secret = try reader.readString()
            guard publicKey.count == 32, secret.count == 64 else {
                throw VaultError.malformedKey("unexpected Ed25519 key sizes")
            }
            let seed = secret.prefix(32)
            key = try NIOSSHPrivateKey(
                ed25519Key: Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            )
            publicBlob.writeString(Array(publicKey))

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curveName = try reader.readStringUTF8()
            let point = try reader.readString()
            let expectedCurve = String(algorithm.dropFirst("ecdsa-sha2-".count))
            guard curveName == expectedCurve else {
                throw VaultError.malformedKey("curve \(curveName) does not match \(algorithm)")
            }
            let scalarWidth = switch algorithm {
            case "ecdsa-sha2-nistp256": 32
            case "ecdsa-sha2-nistp384": 48
            default: 66
            }
            let scalar = try reader.readMPInt(paddedTo: scalarWidth)
            key = switch algorithm {
            case "ecdsa-sha2-nistp256":
                try NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey(rawRepresentation: scalar))
            case "ecdsa-sha2-nistp384":
                try NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey(rawRepresentation: scalar))
            default:
                try NIOSSHPrivateKey(p521Key: P521.Signing.PrivateKey(rawRepresentation: scalar))
            }
            publicBlob.writeString(curveName)
            publicBlob.writeString(Array(point))

        case "ssh-rsa":
            // OpenSSH stores: mpint n, mpint e, mpint d, mpint iqmp, mpint p, mpint q.
            let n = try reader.readMPInt(), e = try reader.readMPInt(), d = try reader.readMPInt()
            let inverseQ = try reader.readMPInt(), p = try reader.readMPInt(), q = try reader.readMPInt()
            let components = RSAComponents(n: n, e: e, d: d, p: p, q: q, inverseQ: inverseQ)
            key = try components.makeKey()
            publicBlob.writeMPInt(e)
            publicBlob.writeMPInt(n)

        default:
            throw VaultError.unsupportedKeyFormat(algorithm)
        }

        let comment = try? reader.readStringUTF8()
        let bodyLength = reader.offset

        // What follows the comment is padding up to the cipher's block size, and OpenSSH insists it counts 1, 2, 3…
        // A file whose padding does not is damaged (or was not written by a tool that follows the format).
        if comment != nil {
            let padding = try reader.readBytes(reader.remaining)
            for (index, byte) in padding.enumerated() where byte != UInt8(truncatingIfNeeded: index + 1) {
                throw wasEncrypted
                    ? VaultError.incorrectPassphrase
                    : VaultError.malformedKey("the padding after the key is wrong; the key file is damaged")
            }
        }

        return DecodedKey(
            key: key,
            algorithm: algorithm,
            comment: comment.flatMap { $0.isEmpty ? nil : $0 },
            publicKeyBlob: publicBlob.data,
            bodyLength: bodyLength
        )
    }
}
