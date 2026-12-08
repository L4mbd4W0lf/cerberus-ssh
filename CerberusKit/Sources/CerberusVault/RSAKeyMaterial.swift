import Foundation
import CryptoKit
import CommonCrypto
import _CryptoExtras
import NIOSSH

/// The numbers of an RSA private key, however it was stored.
struct RSAComponents {
    var n: [UInt8], e: [UInt8], d: [UInt8], p: [UInt8], q: [UInt8]
    /// `iqmp` (q⁻¹ mod p). OpenSSH's format stores it; the crypto library works it out itself.
    var inverseQ: [UInt8]

    /// Keys under 1024 bits are refused, and absurdly large ones: neither is worth the risk.
    static let minimumBits = 1024
    static let maximumBits = 16384

    var bitCount: Int {
        let digits = n.drop { $0 == 0 }
        guard let first = digits.first else { return 0 }
        return (digits.count - 1) * 8 + (8 - first.leadingZeroBitCount)
    }

    /// The public half in the SSH wire format: `string "ssh-rsa"`, `mpint e`, `mpint n`.
    var publicKeyBlob: Data {
        var blob = SSHWireWriter()
        blob.writeString("ssh-rsa")
        blob.writeMPInt(e)
        blob.writeMPInt(n)
        return blob.data
    }

    func makeKey() throws -> NIOSSHPrivateKey {
        guard bitCount >= Self.minimumBits else {
            throw VaultError.unsupportedKeyFormat("This RSA key is only \(bitCount) bits, which is too weak to use. Use at least \(Self.minimumBits).")
        }
        guard bitCount <= Self.maximumBits else { throw VaultError.malformedKey("RSA key is unreasonably large") }
        do {
            let key = try _RSA.Signing.PrivateKey(n: n, e: e, d: d, p: p, q: q)
            return NIOSSHPrivateKey(rsaKey: key, signatureAlgorithm: .sha512)
        } catch {
            throw VaultError.malformedKey("the RSA key's numbers do not fit together")
        }
    }

    /// From a PKCS#1 `RSAPrivateKey`: SEQUENCE { version, n, e, d, p, q, dp, dq, qinv }.
    init(pkcs1 der: Data) throws {
        var reader = DERReader(Array(der))
        guard reader.enterSequence(), reader.readInteger() != nil,
              let n = reader.readInteger(), let e = reader.readInteger(), let d = reader.readInteger(),
              let p = reader.readInteger(), let q = reader.readInteger(),
              reader.readInteger() != nil, reader.readInteger() != nil, let qinv = reader.readInteger()
        else { throw VaultError.malformedKey("not a valid RSA private key") }
        self.n = n; self.e = e; self.d = d; self.p = p; self.q = q; self.inverseQ = qinv
    }

    init(n: [UInt8], e: [UInt8], d: [UInt8], p: [UInt8], q: [UInt8], inverseQ: [UInt8]) {
        self.n = n; self.e = e; self.d = d; self.p = p; self.q = q; self.inverseQ = inverseQ
    }

    /// From a PKCS#8 `PrivateKeyInfo` wrapping an RSA key.
    init(pkcs8 der: Data) throws {
        var reader = DERReader(Array(der))
        guard reader.enterSequence(), reader.readInteger() != nil, reader.isRSAAlgorithmIdentifier(),
              let inner = reader.readOctetString()
        else { throw VaultError.unsupportedKeyFormat("This is not an RSA key. Only RSA, Ed25519 and ECDSA keys are supported.") }
        try self.init(pkcs1: Data(inner))
    }
}

/// Just enough DER to read RSA keys.
struct DERReader {
    private var bytes: [UInt8]
    private var index = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    private mutating func readLength() -> Int? {
        guard index < bytes.count else { return nil }
        let first = bytes[index]
        index += 1
        if first < 0x80 { return Int(first) }
        let count = Int(first & 0x7F)
        guard count > 0, count <= 4, index + count <= bytes.count else { return nil }
        var length = 0
        for _ in 0..<count { length = (length << 8) | Int(bytes[index]); index += 1 }
        return length
    }

    mutating func enterSequence() -> Bool {
        guard index < bytes.count, bytes[index] == 0x30 else { return false }
        index += 1
        return readLength() != nil
    }

    private mutating func readElement(tag: UInt8) -> [UInt8]? {
        guard index < bytes.count, bytes[index] == tag else { return nil }
        index += 1
        guard let length = readLength(), index + length <= bytes.count else { return nil }
        defer { index += length }
        return Array(bytes[index..<index + length])
    }

    /// An INTEGER's bytes with the sign padding removed.
    mutating func readInteger() -> [UInt8]? {
        readElement(tag: 0x02).map { Array($0.drop { $0 == 0 }) }
    }

    mutating func readOctetString() -> [UInt8]? { readElement(tag: 0x04) }

    /// SEQUENCE { OID rsaEncryption (1.2.840.113549.1.1.1), NULL }.
    mutating func isRSAAlgorithmIdentifier() -> Bool {
        guard let sequence = readElement(tag: 0x30) else { return false }
        let rsaOID: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
        return sequence.starts(with: rsaOID)
    }
}

/// The old PEM forms of an RSA key, which is how most legacy keys are stored.
enum LegacyRSAPEM {
    /// A PKCS#1 key protected the old OpenSSL way: `Proc-Type: 4,ENCRYPTED` and
    /// `DEK-Info: <cipher>,<iv>` headers, the key derived from the passphrase with MD5.
    struct Encryption {
        var cipher: String
        var iv: [UInt8]
        var ciphertext: Data
    }

    static func isEncrypted(_ pem: String) -> Bool {
        pem.contains("BEGIN RSA PRIVATE KEY") && pem.contains("ENCRYPTED")
    }

    /// The cipher named in an encrypted old-style key, for display; `nil` if there is none.
    static func cipherName(_ pem: String) -> String? { try? encryption(in: pem).cipher }

    static func encryption(in pem: String) throws -> Encryption {
        let lines = pem.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let dek = lines.first(where: { $0.hasPrefix("DEK-Info:") }) else {
            throw VaultError.unsupportedKeyFormat("This RSA key is encrypted in a format that is not recognised.")
        }
        let parts = dek.dropFirst("DEK-Info:".count).split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, parts[1].count % 2 == 0 else { throw VaultError.malformedKey("bad DEK-Info header") }
        var iv: [UInt8] = []
        var index = parts[1].startIndex
        while index < parts[1].endIndex {
            let next = parts[1].index(index, offsetBy: 2)
            guard let byte = UInt8(parts[1][index..<next], radix: 16) else { throw VaultError.malformedKey("bad DEK-Info iv") }
            iv.append(byte)
            index = next
        }
        let body = lines.filter { !$0.isEmpty && !$0.hasPrefix("-----") && !$0.contains(":") }
        guard let data = Data(base64Encoded: body.joined(), options: [.ignoreUnknownCharacters]) else {
            throw VaultError.malformedKey("key body is not valid base64")
        }
        return Encryption(cipher: parts[0].uppercased(), iv: iv, ciphertext: data)
    }

    /// `nil` when `pem` is not one of the old forms. Throws for an encrypted one without the
    /// passphrase (or with the wrong one).
    static func components(in pem: String, passphrase: String? = nil) throws -> RSAComponents? {
        let text = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPKCS1 = text.contains("-----BEGIN RSA PRIVATE KEY-----")
        let isPKCS8 = text.contains("-----BEGIN PRIVATE KEY-----")
        if text.contains("-----BEGIN ENCRYPTED PRIVATE KEY-----") {
            throw VaultError.unsupportedKeyFormat(
                "This key is encrypted as PKCS#8, which is not supported. Re-save it as an OpenSSH key: ssh-keygen -p -f <key file> (and keep its passphrase)."
            )
        }
        if isPKCS1 && isEncrypted(text) {
            guard let passphrase, !passphrase.isEmpty else { throw VaultError.passphraseRequired }
            let encryption = try encryption(in: text)
            let der = try LegacyPEMCipher.decrypt(encryption, passphrase: passphrase)
            do { return try RSAComponents(pkcs1: der) } catch { throw VaultError.incorrectPassphrase }
        }
        guard isPKCS1 || isPKCS8 else { return nil }

        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") && !$0.contains(":") }
        guard let der = Data(base64Encoded: lines.joined(), options: [.ignoreUnknownCharacters]) else {
            throw VaultError.malformedKey("key body is not valid base64")
        }
        return isPKCS1 ? try RSAComponents(pkcs1: der) : try RSAComponents(pkcs8: der)
    }
}

/// The cipher of an old OpenSSL-protected PEM key: the key comes from the passphrase and the
/// IV's first 8 bytes by repeated MD5 (OpenSSL's `EVP_BytesToKey`, one round), and the data is
/// CBC with PKCS#7 padding. Weak by today's standards, which is why such a key is best
/// converted, but it is how a great many existing keys are protected.
enum LegacyPEMCipher {
    static func decrypt(_ encryption: LegacyRSAPEM.Encryption, passphrase: String) throws -> Data {
        let algorithm: CCAlgorithm, keyLength: Int, blockSize: Int
        switch encryption.cipher {
        case "AES-128-CBC": (algorithm, keyLength, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 16, 16)
        case "AES-192-CBC": (algorithm, keyLength, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 24, 16)
        case "AES-256-CBC": (algorithm, keyLength, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 32, 16)
        case "DES-EDE3-CBC": (algorithm, keyLength, blockSize) = (CCAlgorithm(kCCAlgorithm3DES), 24, 8)
        default: throw VaultError.unsupportedCipher(encryption.cipher)
        }
        guard encryption.iv.count == blockSize, encryption.ciphertext.count % blockSize == 0,
              !encryption.ciphertext.isEmpty else { throw VaultError.malformedKey("bad encrypted key data") }

        // EVP_BytesToKey(MD5, salt = iv[0..<8], count = 1).
        var key: [UInt8] = []
        var previous: [UInt8] = []
        while key.count < keyLength {
            var input = Data(previous)
            input.append(contentsOf: Array(passphrase.utf8))
            input.append(contentsOf: encryption.iv.prefix(8))
            previous = Array(Insecure.MD5.hash(data: input))
            key += previous
        }
        key = Array(key.prefix(keyLength))

        var output = [UInt8](repeating: 0, count: encryption.ciphertext.count + blockSize)
        var produced = 0
        let status = encryption.ciphertext.withUnsafeBytes { cipher in
            CCCrypt(
                CCOperation(kCCDecrypt), algorithm, CCOptions(kCCOptionPKCS7Padding),
                key, keyLength, encryption.iv, cipher.baseAddress, cipher.count,
                &output, output.count, &produced
            )
        }
        // Bad padding is what a wrong passphrase almost always looks like.
        guard status == kCCSuccess else { throw VaultError.incorrectPassphrase }
        return Data(output.prefix(produced))
    }
}
