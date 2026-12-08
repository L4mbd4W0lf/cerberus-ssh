@preconcurrency import Crypto
@preconcurrency import _CryptoExtras
import Foundation
import NIOCore
import NIOSSH

/// The older ciphers and MACs, for servers that offer nothing newer: AES in CTR
/// and CBC modes with HMAC-SHA-2 or HMAC-SHA-1, both the original "encrypt-and-MAC" form
/// (RFC 4253) and OpenSSH's "encrypt-then-MAC" (`-etm@openssh.com`) form. They are offered
/// after AES-GCM, so a server that has GCM still uses it.
///
/// `NIOSSHTransportProtection` is a public extension point, so this lives outside the vendored
/// library.
public enum LegacyTransportProtection {
    /// Every combination, in order of preference (newer first). Add these after the bundled ones.
    public static let schemes: [(NIOSSHTransportProtection & _NIOSSHSendableMetatype).Type] = {
        func with<C: LegacyCipher>(_: C.Type) -> [(NIOSSHTransportProtection & _NIOSSHSendableMetatype).Type] {
            [
                LegacyProtection<C, SHA256ETM>.self, LegacyProtection<C, SHA512ETM>.self,
                LegacyProtection<C, SHA256Plain>.self, LegacyProtection<C, SHA512Plain>.self,
                LegacyProtection<C, SHA1ETM>.self, LegacyProtection<C, SHA1Plain>.self,
            ]
        }
        return with(AES256CTR.self) + with(AES192CTR.self) + with(AES128CTR.self)
            + with(AES256CBC.self) + with(AES192CBC.self) + with(AES128CBC.self)
    }()

    /// The names this adds, for telling the user what a server needs (and tests).
    public static let cipherNames = ["aes256-ctr", "aes192-ctr", "aes128-ctr", "aes256-cbc", "aes192-cbc", "aes128-cbc"]
    public static let macNames = [
        "hmac-sha2-256-etm@openssh.com", "hmac-sha2-512-etm@openssh.com", "hmac-sha2-256", "hmac-sha2-512",
        "hmac-sha1-etm@openssh.com", "hmac-sha1",
    ]
}

// MARK: Ciphers

protocol LegacyCipher: Sendable {
    static var name: String { get }
    static var keySize: Int { get }
    static var isCBC: Bool { get }
}

enum AES128CTR: LegacyCipher { static let name = "aes128-ctr"; static let keySize = 16; static let isCBC = false }
enum AES192CTR: LegacyCipher { static let name = "aes192-ctr"; static let keySize = 24; static let isCBC = false }
enum AES256CTR: LegacyCipher { static let name = "aes256-ctr"; static let keySize = 32; static let isCBC = false }
enum AES128CBC: LegacyCipher { static let name = "aes128-cbc"; static let keySize = 16; static let isCBC = true }
enum AES192CBC: LegacyCipher { static let name = "aes192-cbc"; static let keySize = 24; static let isCBC = true }
enum AES256CBC: LegacyCipher { static let name = "aes256-cbc"; static let keySize = 32; static let isCBC = true }

// MARK: MACs

protocol LegacyMAC: Sendable {
    static var name: String { get }
    static var keySize: Int { get }
    static var macBytes: Int { get }
    /// Encrypt-then-MAC: the MAC covers the ciphertext and the length is not encrypted.
    static var encryptThenMAC: Bool { get }
    static func authenticate(key: SymmetricKey, parts: [Data]) -> Data
}

private func hmac<H: HashFunction>(_: H.Type, key: SymmetricKey, parts: [Data]) -> Data {
    var mac = HMAC<H>(key: key)
    for part in parts { mac.update(data: part) }
    return Data(mac.finalize())
}

enum SHA256Plain: LegacyMAC {
    static let name = "hmac-sha2-256"; static let keySize = 32; static let macBytes = 32; static let encryptThenMAC = false
    static func authenticate(key: SymmetricKey, parts: [Data]) -> Data { hmac(SHA256.self, key: key, parts: parts) }
}
enum SHA256ETM: LegacyMAC {
    static let name = "hmac-sha2-256-etm@openssh.com"; static let keySize = 32; static let macBytes = 32; static let encryptThenMAC = true
    static func authenticate(key: SymmetricKey, parts: [Data]) -> Data { hmac(SHA256.self, key: key, parts: parts) }
}
enum SHA512Plain: LegacyMAC {
    static let name = "hmac-sha2-512"; static let keySize = 64; static let macBytes = 64; static let encryptThenMAC = false
    static func authenticate(key: SymmetricKey, parts: [Data]) -> Data { hmac(SHA512.self, key: key, parts: parts) }
}
enum SHA512ETM: LegacyMAC {
    static let name = "hmac-sha2-512-etm@openssh.com"; static let keySize = 64; static let macBytes = 64; static let encryptThenMAC = true
    static func authenticate(key: SymmetricKey, parts: [Data]) -> Data { hmac(SHA512.self, key: key, parts: parts) }
}
enum SHA1Plain: LegacyMAC {
    static let name = "hmac-sha1"; static let keySize = 20; static let macBytes = 20; static let encryptThenMAC = false
    static func authenticate(key: SymmetricKey, parts: [Data]) -> Data { hmac(Insecure.SHA1.self, key: key, parts: parts) }
}
enum SHA1ETM: LegacyMAC {
    static let name = "hmac-sha1-etm@openssh.com"; static let keySize = 20; static let macBytes = 20; static let encryptThenMAC = true
    static func authenticate(key: SymmetricKey, parts: [Data]) -> Data { hmac(Insecure.SHA1.self, key: key, parts: parts) }
}

// MARK: The protection

enum LegacyProtectionError: Error {
    case invalidKeySize, badLength, macMismatch, badPadding
}

/// A cipher's running state in one direction. CTR keeps a counter that carries on from packet to
/// packet; CBC chains from the last ciphertext block. Packets are always whole blocks.
private struct CipherStream {
    var key: SymmetricKey
    /// CTR: the next counter block. CBC: the previous ciphertext block (the IV for the next one).
    var block: [UInt8]

    init(key: SymmetricKey, iv: [UInt8]) throws {
        guard iv.count == 16 else { throw LegacyProtectionError.invalidKeySize }
        self.key = key
        self.block = iv
    }

    mutating func advanceCounter(by blocks: Int) {
        var carry = blocks
        var index = 15
        while carry > 0, index >= 0 {
            let sum = Int(block[index]) + (carry & 0xFF)
            block[index] = UInt8(sum & 0xFF)
            carry = (carry >> 8) + (sum >> 8)
            index -= 1
        }
    }

    mutating func encrypt(_ plaintext: Data, cbc: Bool) throws -> Data {
        guard plaintext.count % 16 == 0 else { throw LegacyProtectionError.badLength }
        if plaintext.isEmpty { return plaintext }
        if cbc {
            let ciphertext = try AES._CBC.encrypt(plaintext, using: key, iv: try AES._CBC.IV(ivBytes: block), noPadding: true)
            block = Array(ciphertext.suffix(16))
            return ciphertext
        }
        let ciphertext = try AES._CTR.encrypt(plaintext, using: key, nonce: try AES._CTR.Nonce(nonceBytes: block))
        advanceCounter(by: plaintext.count / 16)
        return ciphertext
    }

    mutating func decrypt(_ ciphertext: Data, cbc: Bool) throws -> Data {
        guard ciphertext.count % 16 == 0 else { throw LegacyProtectionError.badLength }
        if ciphertext.isEmpty { return ciphertext }
        if cbc {
            let plaintext = try AES._CBC.decrypt(ciphertext, using: key, iv: try AES._CBC.IV(ivBytes: block), noPadding: true)
            block = Array(ciphertext.suffix(16))
            return plaintext
        }
        let plaintext = try AES._CTR.decrypt(ciphertext, using: key, nonce: try AES._CTR.Nonce(nonceBytes: block))
        advanceCounter(by: ciphertext.count / 16)
        return plaintext
    }
}

final class LegacyProtection<Cipher: LegacyCipher, MAC: LegacyMAC>: NIOSSHTransportProtection, _NIOSSHSendableMetatype {
    static var cipherName: String { Cipher.name }
    static var macName: String? { MAC.name }
    static var cipherBlockSize: Int { 16 }
    static var keySizes: ExpectedKeySizes { .init(ivSize: 16, encryptionKeySize: Cipher.keySize, macKeySize: MAC.keySize) }

    var macBytes: Int { MAC.macBytes }
    /// With encrypt-then-MAC the length stays readable; otherwise it is encrypted with the rest.
    var lengthEncrypted: Bool { !MAC.encryptThenMAC }

    private var outbound: CipherStream
    private var inbound: CipherStream
    private var outboundMACKey: SymmetricKey
    private var inboundMACKey: SymmetricKey

    required init(initialKeys: NIOSSHSessionKeys) throws {
        (outbound, inbound, outboundMACKey, inboundMACKey) = try Self.streams(from: initialKeys)
    }

    func updateKeys(_ newKeys: NIOSSHSessionKeys) throws {
        (outbound, inbound, outboundMACKey, inboundMACKey) = try Self.streams(from: newKeys)
    }

    private static func streams(from keys: NIOSSHSessionKeys) throws -> (CipherStream, CipherStream, SymmetricKey, SymmetricKey) {
        guard keys.outboundEncryptionKey.bitCount == Cipher.keySize * 8, keys.inboundEncryptionKey.bitCount == Cipher.keySize * 8,
              keys.outboundMACKey.bitCount == MAC.keySize * 8, keys.inboundMACKey.bitCount == MAC.keySize * 8
        else { throw LegacyProtectionError.invalidKeySize }
        return (
            try CipherStream(key: keys.outboundEncryptionKey, iv: keys.initialOutboundIV),
            try CipherStream(key: keys.inboundEncryptionKey, iv: keys.initialInboundIV),
            keys.outboundMACKey, keys.inboundMACKey
        )
    }

    private static func sequence(_ number: UInt32) -> Data {
        Data([UInt8(number >> 24), UInt8((number >> 16) & 0xFF), UInt8((number >> 8) & 0xFF), UInt8(number & 0xFF)])
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }

    // MARK: Reading

    /// The first cipher block, decrypted just far enough to learn the packet's length.
    func decryptFirstBlock(_ source: inout ByteBuffer) throws {
        // With encrypt-then-MAC the length is not encrypted: nothing to do.
        guard !MAC.encryptThenMAC else { return }
        guard let first = source.getBytes(at: source.readerIndex, length: 16) else { throw LegacyProtectionError.badLength }
        let plain = try inbound.decrypt(Data(first), cbc: Cipher.isCBC)
        source.setBytes(plain, at: source.readerIndex)
    }

    func decryptAndVerifyRemainingPacket(_ source: inout ByteBuffer, sequenceNumber: UInt32) throws -> ByteBuffer {
        guard let length = source.getInteger(at: source.readerIndex, as: UInt32.self) else { throw LegacyProtectionError.badLength }
        let packetLength = Int(length)
        let total = 4 + packetLength
        // The cipher works on whole blocks: all of the packet, or (with the length left in the
        // clear for encrypt-then-MAC) everything after the length.
        let encryptedBytes = MAC.encryptThenMAC ? packetLength : total
        guard packetLength >= 5, encryptedBytes % 16 == 0, source.readableBytes >= total + macBytes else {
            throw LegacyProtectionError.badLength
        }

        let start = source.readerIndex
        guard let macBytesRead = source.getBytes(at: start + total, length: macBytes) else { throw LegacyProtectionError.badLength }
        let receivedMAC = Data(macBytesRead)

        var plaintext: Data
        if MAC.encryptThenMAC {
            // Check the MAC over the sequence number, the plain length and the ciphertext first.
            guard let whole = source.getBytes(at: start, length: total) else { throw LegacyProtectionError.badLength }
            let expected = MAC.authenticate(key: inboundMACKey, parts: [Self.sequence(sequenceNumber), Data(whole)])
            guard Self.constantTimeEqual(expected, receivedMAC) else { throw LegacyProtectionError.macMismatch }
            let body = try inbound.decrypt(Data(whole.dropFirst(4)), cbc: Cipher.isCBC)
            plaintext = body
        } else {
            // The first block was decrypted by `decryptFirstBlock`; this does the rest.
            guard let firstPlain = source.getBytes(at: start, length: 16),
                  let rest = source.getBytes(at: start + 16, length: total - 16) else { throw LegacyProtectionError.badLength }
            let restPlain = try inbound.decrypt(Data(rest), cbc: Cipher.isCBC)
            let packet = Data(firstPlain) + restPlain
            let expected = MAC.authenticate(key: inboundMACKey, parts: [Self.sequence(sequenceNumber), packet])
            guard Self.constantTimeEqual(expected, receivedMAC) else { throw LegacyProtectionError.macMismatch }
            plaintext = Data(packet.dropFirst(4))
        }

        source.moveReaderIndex(forwardBy: total + macBytes)

        // `plaintext` is: padding length, payload, padding.
        guard let paddingLength = plaintext.first.map(Int.init), paddingLength >= 4,
              plaintext.count >= 1 + paddingLength else { throw LegacyProtectionError.badPadding }
        let payload = plaintext.dropFirst().dropLast(paddingLength)
        var result = ByteBufferAllocator().buffer(capacity: payload.count)
        result.writeBytes(payload)
        return result
    }

    // MARK: Writing

    func encryptPacket(_ destination: inout ByteBuffer, sequenceNumber: UInt32) throws {
        let start = destination.readerIndex
        guard let plain = destination.getBytes(at: start, length: destination.readableBytes), plain.count >= 5 else {
            throw LegacyProtectionError.badLength
        }
        let packet = Data(plain)

        let mac: Data
        let ciphertext: Data
        if MAC.encryptThenMAC {
            // Encrypt everything after the length, then MAC the sequence number, length and ciphertext.
            let encrypted = try outbound.encrypt(packet.dropFirst(4), cbc: Cipher.isCBC)
            ciphertext = packet.prefix(4) + encrypted
            mac = MAC.authenticate(key: outboundMACKey, parts: [Self.sequence(sequenceNumber), ciphertext])
        } else {
            // MAC the plain packet, then encrypt all of it, length included.
            mac = MAC.authenticate(key: outboundMACKey, parts: [Self.sequence(sequenceNumber), packet])
            ciphertext = try outbound.encrypt(packet, cbc: Cipher.isCBC)
        }
        destination.setBytes(ciphertext, at: start)
        destination.writeBytes(mac)
    }
}
