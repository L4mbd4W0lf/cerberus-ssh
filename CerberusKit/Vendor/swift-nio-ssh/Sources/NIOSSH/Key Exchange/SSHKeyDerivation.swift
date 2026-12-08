//===----------------------------------------------------------------------===//
//
// CerberusSSH patch: key derivation that can produce more bytes than one hash output
// (RFC 4253 §7.2), which AES-256 with SHA-1, or an HMAC-SHA-512 key with SHA-256, needs.
//
//===----------------------------------------------------------------------===//

@preconcurrency import Crypto
import NIOCore

enum SSHKeyDerivation {
    /// - Parameters:
    ///   - baseHasher: a hasher already fed `K` (as an mpint) and the exchange hash `H`.
    ///   - discriminator: the letter `A`…`F` that says which key this is.
    ///   - length: how many bytes are wanted.
    ///
    /// The first block is `HASH(K || H || X || session_id)`; each further block is
    /// `HASH(K || H || everything produced so far)`; the result is cut to `length`.
    static func bytes<Hasher: HashFunction>(
        baseHasher: Hasher, discriminator: UInt8, sessionID: ByteBuffer, length: Int
    ) -> [UInt8] {
        var first = baseHasher
        first.update(data: [discriminator])
        first.update(data: sessionID.readableBytesView)
        var output = Array(first.finalize())

        while output.count < length {
            var next = baseHasher
            next.update(data: output)
            output += Array(next.finalize())
        }
        return Array(output.prefix(length))
    }
}
