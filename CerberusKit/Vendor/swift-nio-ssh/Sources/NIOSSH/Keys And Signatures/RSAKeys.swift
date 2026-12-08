//===----------------------------------------------------------------------===//
//
// CerberusSSH patch: RSA keys (user keys and server host keys).
//
// Upstream swift-nio-ssh has no RSA. This file adds the pieces that do not touch the key,
// signature and handshake enums, which are patched in their own files.
//
//===----------------------------------------------------------------------===//

@preconcurrency import Crypto
@preconcurrency import _CryptoExtras
import NIOCore

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// The signature algorithms an RSA key can sign and verify with.
///
/// The key blob is always `ssh-rsa`; what differs is the hash. `ssh-rsa` means SHA-1 and is
/// what old servers understand. `rsa-sha2-256` and `rsa-sha2-512` (RFC 8332) are what current
/// servers want, and are tried first.
public enum NIOSSHRSASignatureAlgorithm: String, Sendable, Hashable, CaseIterable {
    case sha512 = "rsa-sha2-512"
    case sha256 = "rsa-sha2-256"
    /// SHA-1, as `ssh-rsa`. Weak, and refused by recent servers, but all that very old ones know.
    case sha1 = "ssh-rsa"

    internal var name: String { rawValue }

    internal static func named<Bytes: Collection>(_ bytes: Bytes) -> NIOSSHRSASignatureAlgorithm?
    where Bytes.Element == UInt8 {
        allCases.first { bytes.elementsEqual($0.rawValue.utf8) }
    }
}

/// An RSA public key: the modulus and exponent, big-endian with no leading zeros.
internal struct RSAPublicKeyData: Hashable, Sendable {
    var n: Data
    var e: Data
    /// Which signature algorithm a request made with this key names. Not part of the key's
    /// identity: two keys with the same numbers are the same key.
    var signatureAlgorithm: NIOSSHRSASignatureAlgorithm

    init(n: some Collection<UInt8>, e: some Collection<UInt8>, signatureAlgorithm: NIOSSHRSASignatureAlgorithm = .sha1) {
        self.n = Data(n.drop { $0 == 0 })
        self.e = Data(e.drop { $0 == 0 })
        self.signatureAlgorithm = signatureAlgorithm
    }

    static func == (lhs: RSAPublicKeyData, rhs: RSAPublicKeyData) -> Bool { lhs.n == rhs.n && lhs.e == rhs.e }
    func hash(into hasher: inout Hasher) { hasher.combine(n); hasher.combine(e) }

    /// RSA keys under about 1024 bits are refused: they are not worth trusting, and it keeps
    /// absurd values out of the crypto library.
    static let minimumBits = 1024
    static let maximumBits = 16384

    var bitCount: Int {
        guard let first = n.first else { return 0 }
        return (n.count - 1) * 8 + (8 - first.leadingZeroBitCount)
    }

    func isValidSignature(_ signature: Data, for message: some DataProtocol, algorithm: NIOSSHRSASignatureAlgorithm) -> Bool {
        guard bitCount >= Self.minimumBits, bitCount <= Self.maximumBits,
              let key = try? _RSA.Signing.PublicKey(n: n, e: e) else { return false }
        let sig = _RSA.Signing.RSASignature(rawRepresentation: signature)
        let bytes = Data(message)
        switch algorithm {
        case .sha1: return key.isValidSignature(sig, for: Insecure.SHA1.hash(data: bytes), padding: .insecurePKCS1v1_5)
        case .sha256: return key.isValidSignature(sig, for: SHA256.hash(data: bytes), padding: .insecurePKCS1v1_5)
        case .sha512: return key.isValidSignature(sig, for: SHA512.hash(data: bytes), padding: .insecurePKCS1v1_5)
        }
    }
}

internal func rsaSign(
    _ message: some DataProtocol, with key: _RSA.Signing.PrivateKey, algorithm: NIOSSHRSASignatureAlgorithm
) throws -> Data {
    let bytes = Data(message)
    let signature: _RSA.Signing.RSASignature
    switch algorithm {
    case .sha1: signature = try key.signature(for: Insecure.SHA1.hash(data: bytes), padding: .insecurePKCS1v1_5)
    case .sha256: signature = try key.signature(for: SHA256.hash(data: bytes), padding: .insecurePKCS1v1_5)
    case .sha512: signature = try key.signature(for: SHA512.hash(data: bytes), padding: .insecurePKCS1v1_5)
    }
    return signature.rawRepresentation
}

extension ByteBuffer {
    /// `string "ssh-rsa"`, then `mpint e` and `mpint n` (the order is the wire format's).
    mutating func writeRSAPublicKey(_ key: RSAPublicKeyData) -> Int {
        var written = 0
        written += self.writePositiveMPInt(key.e)
        written += self.writePositiveMPInt(key.n)
        return written
    }

    /// Reads `mpint e`, `mpint n` after the key type has been read. Not safe to call alone: the
    /// caller rewinds on failure.
    mutating func readRSAPublicKey() throws -> NIOSSHPublicKey? {
        guard let e = self.readSSHString(), let n = self.readSSHString() else { return nil }
        let key = RSAPublicKeyData(n: n.readableBytesView, e: e.readableBytesView)
        guard key.bitCount >= RSAPublicKeyData.minimumBits, key.bitCount <= RSAPublicKeyData.maximumBits,
              !key.e.isEmpty else {
            throw NIOSSHError.invalidKeySize
        }
        return NIOSSHPublicKey(backingKey: .rsa(key))
    }
}

extension NIOSSHPrivateKey {
    /// An RSA private key that signs with `signatureAlgorithm`.
    public init(rsaKey key: _RSA.Signing.PrivateKey, signatureAlgorithm: NIOSSHRSASignatureAlgorithm = .sha512) {
        self.init(backingKey: .rsa(key, signatureAlgorithm))
    }

    /// The same key, set to sign with another algorithm. A login to an old server is retried
    /// with `.sha1` when the SHA-2 algorithms are refused.
    public func withRSASignatureAlgorithm(_ algorithm: NIOSSHRSASignatureAlgorithm) -> NIOSSHPrivateKey {
        guard case .rsa(let key, _) = backingKey else { return self }
        return NIOSSHPrivateKey(backingKey: .rsa(key, algorithm))
    }

    /// Whether this is an RSA key.
    public var isRSA: Bool {
        if case .rsa = backingKey { return true }
        return false
    }
}

extension NIOSSHPublicKey {
    /// Whether this is an RSA key.
    public var isRSA: Bool {
        if case .rsa = backingKey { return true }
        return false
    }

    /// The same RSA key, naming `algorithm` in a user-auth request (for a key whose signing is done
    /// elsewhere, such as an ssh-agent, where the algorithm is chosen by the caller). Other kinds are returned as they are.
    public func withRSASignatureAlgorithm(_ algorithm: NIOSSHRSASignatureAlgorithm) -> NIOSSHPublicKey {
        guard case .rsa(let data) = backingKey else { return self }
        return NIOSSHPublicKey(backingKey: .rsa(RSAPublicKeyData(n: data.n, e: data.e, signatureAlgorithm: algorithm)))
    }
}

/// The modulus and exponent read out of a PKCS#1 `RSAPublicKey` (a DER SEQUENCE of two
/// INTEGERs), which is how the crypto library hands out a public key.
internal struct RSAPublicNumbers {
    var n: [UInt8]
    var e: [UInt8]

    init(pkcs1DER der: Data) {
        var reader = DERReader(Array(der))
        guard reader.enterSequence(), let n = reader.readInteger(), let e = reader.readInteger() else {
            self.n = []
            self.e = []
            return
        }
        self.n = n
        self.e = e
    }
}

/// Just enough DER to read PKCS#1 keys.
internal struct DERReader {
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

    /// An INTEGER's bytes, with the sign padding removed.
    mutating func readInteger() -> [UInt8]? {
        guard index < bytes.count, bytes[index] == 0x02 else { return nil }
        index += 1
        guard let length = readLength(), index + length <= bytes.count else { return nil }
        let value = Array(bytes[index..<index + length])
        index += length
        return Array(value.drop { $0 == 0 })
    }
}
