import Foundation
import CryptoKit
import _CryptoExtras

/// The kinds of key CerberusSSH can generate. Ed25519 is the better choice wherever the
/// server accepts it; RSA is for the old servers that do not.
public enum SSHKeyAlgorithm: String, CaseIterable, Sendable, Identifiable {
    case ed25519, ecdsaP256, ecdsaP384, rsa3072, rsa4096, rsa2048

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ed25519: "Ed25519 (recommended)"
        case .ecdsaP256: "ECDSA P-256"
        case .ecdsaP384: "ECDSA P-384"
        case .rsa2048: "RSA 2048 (older servers)"
        case .rsa3072: "RSA 3072 (older servers)"
        case .rsa4096: "RSA 4096 (older servers, slow to make)"
        }
    }

    var rsaKeySize: _RSA.Signing.KeySize? {
        switch self {
        case .rsa2048: .bits2048
        case .rsa3072: .bits3072
        case .rsa4096: .bits4096
        default: nil
        }
    }

    public var wireName: String {
        switch self {
        case .ed25519: "ssh-ed25519"
        case .ecdsaP256: "ecdsa-sha2-nistp256"
        case .ecdsaP384: "ecdsa-sha2-nistp384"
        case .rsa2048, .rsa3072, .rsa4096: "ssh-rsa"
        }
    }
}

/// A freshly generated key: the private key as an unencrypted OpenSSH file (the vault
/// seals it), and the public half.
public struct GeneratedKey: Sendable {
    public var privateKeyPEM: String
    public var algorithm: String
    public var publicKeyBlob: Data
    public var publicKeyLine: String
    public var fingerprintSHA256: String
}

/// Makes keys and writes them in OpenSSH's private-key file format, so that what is kept
/// in the vault can be read by `ssh-keygen` and every other tool.
public enum SSHKeyGenerator {
    /// Making an RSA key can take seconds (4096 bits especially); call it off the main thread.
    public static func generate(_ algorithm: SSHKeyAlgorithm, comment: String = "") throws -> GeneratedKey {
        var publicBlob = SSHWireWriter()
        var section = SSHWireWriter()
        let check = UInt32.random(in: .min ... .max)
        section.writeUInt32(check)
        section.writeUInt32(check)
        section.writeString(algorithm.wireName)
        publicBlob.writeString(algorithm.wireName)

        switch algorithm {
        case .ed25519:
            let key = Curve25519.Signing.PrivateKey()
            let seed = [UInt8](key.rawRepresentation)
            let publicKey = [UInt8](key.publicKey.rawRepresentation)
            publicBlob.writeString(publicKey)
            section.writeString(publicKey)
            section.writeString(seed + publicKey)

        case .ecdsaP256:
            let key = P256.Signing.PrivateKey()
            writeECDSA(curve: "nistp256", point: [UInt8](key.publicKey.x963Representation),
                       scalar: [UInt8](key.rawRepresentation), publicBlob: &publicBlob, section: &section)

        case .ecdsaP384:
            let key = P384.Signing.PrivateKey()
            writeECDSA(curve: "nistp384", point: [UInt8](key.publicKey.x963Representation),
                       scalar: [UInt8](key.rawRepresentation), publicBlob: &publicBlob, section: &section)

        case .rsa2048, .rsa3072, .rsa4096:
            guard let size = algorithm.rsaKeySize else { fatalError("unreachable") }
            let key = try _RSA.Signing.PrivateKey(keySize: size)
            let components: RSAComponents
            if let pkcs1 = try? RSAComponents(pkcs1: key.derRepresentation) {
                components = pkcs1
            } else {
                components = try RSAComponents(pkcs8: key.pkcs8DERRepresentation)
            }
            // The public half, then the private numbers in OpenSSH's order.
            publicBlob = SSHWireWriter()
            publicBlob.writeString("ssh-rsa")
            publicBlob.writeMPInt(components.e)
            publicBlob.writeMPInt(components.n)
            section.writeMPInt(components.n)
            section.writeMPInt(components.e)
            section.writeMPInt(components.d)
            section.writeMPInt(components.inverseQ)
            section.writeMPInt(components.p)
            section.writeMPInt(components.q)
        }

        section.writeString(comment)
        // Pad to the cipher block size (8 for "none") with 1, 2, 3…
        var pad: UInt8 = 1
        while section.data.count % 8 != 0 { section.append(byte: pad); pad += 1 }

        var file = SSHWireWriter()
        file.append(bytes: OpenSSHKeyParser.magic)
        file.writeString("none")
        file.writeString("none")
        file.writeString([UInt8]())
        file.writeUInt32(1)
        file.writeString(publicBlob.data)
        file.writeString(section.data)

        let base64 = file.data.base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<end]))
            index = end
        }
        let pem = ([OpenSSHKeyParser.beginMarker] + lines + [OpenSSHKeyParser.endMarker]).joined(separator: "\n") + "\n"

        return GeneratedKey(
            privateKeyPEM: pem,
            algorithm: algorithm.wireName,
            publicKeyBlob: publicBlob.data,
            publicKeyLine: OpenSSHPublicKey.line(algorithm: algorithm.wireName, blob: publicBlob.data, comment: comment),
            fingerprintSHA256: SSHFingerprint.sha256(ofPublicKeyBlob: publicBlob.data)
        )
    }

    private static func writeECDSA(
        curve: String, point: [UInt8], scalar: [UInt8],
        publicBlob: inout SSHWireWriter, section: inout SSHWireWriter
    ) {
        publicBlob.writeString(curve)
        publicBlob.writeString(point)
        section.writeString(curve)
        section.writeString(point)
        // The private scalar is an SSH "mpint": no leading zeros, and a zero byte in
        // front when the top bit is set so it is not read as negative.
        var digits = Array(scalar.drop { $0 == 0 })
        if let first = digits.first, first & 0x80 != 0 { digits.insert(0, at: 0) }
        section.writeString(digits)
    }
}

/// The one-line public key format used by `authorized_keys` and `.pub` files.
public enum OpenSSHPublicKey {
    public struct Parsed: Equatable, Sendable {
        public var algorithm: String
        public var blob: Data
        public var comment: String?
    }

    public static func line(algorithm: String, blob: Data, comment: String?) -> String {
        let base = "\(algorithm) \(blob.base64EncodedString())"
        guard let comment, !comment.isEmpty else { return base }
        return base + " " + comment
    }

    /// Reads `ssh-ed25519 AAAA… comment`. Leading `authorized_keys` options are not
    /// understood; a `.pub` file never has them.
    public static func parse(_ text: String) throws -> Parsed {
        let firstLine = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? ""
        let parts = firstLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2, let blob = Data(base64Encoded: parts[1]) else {
            throw VaultError.malformedKey("not a public key line (expected: type base64 [comment])")
        }
        var reader = SSHWireReader(blob)
        guard (try? reader.readStringUTF8()) == parts[0] else {
            throw VaultError.malformedKey("the public key's type does not match its contents")
        }
        return Parsed(algorithm: parts[0], blob: blob, comment: parts.count > 2 ? parts[2] : nil)
    }
}
