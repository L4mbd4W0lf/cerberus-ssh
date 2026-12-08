//===----------------------------------------------------------------------===//
//
// CerberusSSH patch: finite-field Diffie-Hellman key exchange, client side only
// (RFC 4253 §8 for `diffie-hellman-group14-sha1`, RFC 8268 for `-sha256`), for servers old
// enough to offer nothing newer.
//
//===----------------------------------------------------------------------===//

@preconcurrency import Crypto
import NIOCore

/// A DH group and the hash its exchange uses.
internal protocol DiffieHellmanSpec {
    associatedtype Hasher: HashFunction
    static var algorithmName: Substring { get }
    static var prime: BigUInt { get }
}

/// The 2048-bit MODP group of RFC 3526 §3 (generator 2).
private let group14Prime = BigUInt(bytes: hexBytes("""
    FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD\
    EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED\
    EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F\
    83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B\
    E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510\
    15728E5A8AACAA68FFFFFFFFFFFFFFFF
    """))

private func hexBytes(_ text: String) -> [UInt8] {
    var bytes: [UInt8] = []
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        bytes.append(UInt8(text[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}

internal enum DiffieHellmanGroup14SHA1: DiffieHellmanSpec {
    typealias Hasher = Insecure.SHA1
    static let algorithmName: Substring = "diffie-hellman-group14-sha1"
    static var prime: BigUInt { group14Prime }
}

internal enum DiffieHellmanGroup14SHA256: DiffieHellmanSpec {
    typealias Hasher = SHA256
    static let algorithmName: Substring = "diffie-hellman-group14-sha256"
    static var prime: BigUInt { group14Prime }
}

struct DiffieHellmanKeyExchange<Spec: DiffieHellmanSpec>: EllipticCurveKeyExchangeProtocol {
    private var previousSessionIdentifier: ByteBuffer?
    private var ourRole: SSHConnectionRole
    private var privateExponent: BigUInt
    /// `e = g^x mod p`, which the client sends.
    private var publicValue: BigUInt

    init(ourRole: SSHConnectionRole, previousSessionIdentifier: ByteBuffer?) {
        self.ourRole = ourRole
        self.previousSessionIdentifier = previousSessionIdentifier

        // A random exponent of 512 bits, which is more than the group's strength needs and well
        // below the prime (2048 bits), so it is always in range.
        var bytes = [UInt8](repeating: 0, count: 64)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        bytes[0] |= 0x80
        self.privateExponent = BigUInt(bytes: bytes)
        self.publicValue = BigUInt(2).power(self.privateExponent, modulus: Spec.prime)
    }

    static var keyExchangeAlgorithmNames: [Substring] { [Spec.algorithmName] }

    func initiateKeyExchangeClientSide(allocator: ByteBufferAllocator) -> SSHMessage.KeyExchangeECDHInitMessage {
        precondition(self.ourRole.isClient, "Only clients may initiate the client side key exchange!")
        var buffer = allocator.buffer(capacity: 260)
        buffer.writeBytes(self.publicValue.mpintBytes)
        return .init(publicKey: buffer)
    }

    /// This client does not act as a server.
    mutating func completeKeyExchangeServerSide(
        clientKeyExchangeMessage message: SSHMessage.KeyExchangeECDHInitMessage,
        serverHostKey: NIOSSHPrivateKey,
        initialExchangeBytes: inout ByteBuffer,
        allocator: ByteBufferAllocator,
        expectedKeySizes: ExpectedKeySizes
    ) throws -> (KeyExchangeResult, SSHMessage.KeyExchangeECDHReplyMessage) {
        throw NIOSSHError.keyExchangeNegotiationFailure
    }

    mutating func receiveServerKeyExchangePayload(
        serverKeyExchangeMessage message: SSHMessage.KeyExchangeECDHReplyMessage,
        initialExchangeBytes: inout ByteBuffer,
        allocator: ByteBufferAllocator,
        expectedKeySizes: ExpectedKeySizes
    ) throws -> KeyExchangeResult {
        precondition(self.ourRole.isClient, "Only clients may receive a server key exchange packet!")

        // The server's value f must lie strictly between 1 and p-1, or the shared secret would be
        // trivial (RFC 4253 §8).
        let prime = Spec.prime
        let f = BigUInt(bytes: message.publicKey.readableBytesView)
        let primeMinusOne = prime.subtracting(.one)
        guard BigUInt.one < f, f < primeMinusOne else { throw NIOSSHError.invalidKeySize }

        let sharedSecret = f.power(self.privateExponent, modulus: prime)
        guard BigUInt.one < sharedSecret, sharedSecret < primeMinusOne else { throw NIOSSHError.invalidKeySize }

        // The exchange hash covers: V_C, V_S, I_C, I_S (already in `initialExchangeBytes`), the
        // host key K_S, e, f, and K, the last three as mpints.
        initialExchangeBytes.writeCompositeSSHString { $0.writeSSHHostKey(message.hostKey) }
        initialExchangeBytes.writeCompositeSSHString { $0.writeBytes(self.publicValue.mpintBytes) }
        initialExchangeBytes.writeCompositeSSHString { $0.writeBytes(f.mpintBytes) }

        var secretBytes = ByteBufferAllocator().buffer(capacity: 260)
        secretBytes.writeCompositeSSHString { $0.writeBytes(sharedSecret.mpintBytes) }

        var hasher = Spec.Hasher()
        hasher.update(data: initialExchangeBytes.readableBytesView)
        hasher.update(data: secretBytes.readableBytesView)
        let exchangeHash = hasher.finalize()

        guard message.hostKey.isValidSignature(message.signature, for: exchangeHash) else {
            throw NIOSSHError.invalidExchangeHashSignature
        }

        let sessionID: ByteBuffer
        if let previous = self.previousSessionIdentifier {
            sessionID = previous
        } else {
            var bytes = allocator.buffer(capacity: Spec.Hasher.Digest.byteCount)
            bytes.writeContiguousBytes(exchangeHash)
            sessionID = bytes
        }

        // Keys: HASH(K || H || letter || session_id), extended where more bytes are wanted.
        var base = Spec.Hasher()
        base.update(data: secretBytes.readableBytesView)
        exchangeHash.withUnsafeBytes { base.update(bufferPointer: $0) }
        func derive(_ letter: Character, _ length: Int) -> [UInt8] {
            SSHKeyDerivation.bytes(baseHasher: base, discriminator: letter.asciiValue!, sessionID: sessionID, length: length)
        }
        let keys = NIOSSHSessionKeys(
            initialInboundIV: derive("B", expectedKeySizes.ivSize),
            initialOutboundIV: derive("A", expectedKeySizes.ivSize),
            inboundEncryptionKey: SymmetricKey(data: derive("D", expectedKeySizes.encryptionKeySize)),
            outboundEncryptionKey: SymmetricKey(data: derive("C", expectedKeySizes.encryptionKeySize)),
            inboundMACKey: SymmetricKey(data: derive("F", expectedKeySizes.macKeySize)),
            outboundMACKey: SymmetricKey(data: derive("E", expectedKeySizes.macKeySize))
        )
        return KeyExchangeResult(sessionID: sessionID, keys: keys)
    }
}
