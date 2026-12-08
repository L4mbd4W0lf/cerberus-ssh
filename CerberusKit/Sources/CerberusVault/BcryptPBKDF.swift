import Foundation
import CryptoKit

/// `bcrypt_pbkdf`, the key-derivation function OpenSSH uses to protect private keys
/// (`kdf = bcrypt` in the `openssh-key-v1` container). Ported from OpenBSD's
/// `bcrypt_pbkdf.c` / `blowfish.c`.
///
/// It is *not* the password-hashing `bcrypt`: it runs the Eksblowfish key schedule
/// with SHA-512 pre-hashing and a PBKDF2-style output loop.
enum BcryptPBKDF {
    /// Derives `keyLength` bytes from `passphrase` and `salt`.
    static func derive(
        passphrase: [UInt8],
        salt: [UInt8],
        rounds: Int,
        keyLength: Int
    ) throws -> [UInt8] {
        guard rounds >= 1, keyLength >= 1, keyLength <= 1024, !passphrase.isEmpty, !salt.isEmpty else {
            throw VaultError.malformedKey("invalid bcrypt-pbkdf parameters")
        }

        let hashedPass = [UInt8](SHA512.hash(data: passphrase))
        let stride = (keyLength + 31) / 32
        var amount = (keyLength + stride - 1) / stride

        var key = [UInt8](repeating: 0, count: keyLength)
        var remaining = keyLength
        var count: UInt32 = 1

        while remaining > 0 {
            var countedSalt = salt
            countedSalt.append(contentsOf: [
                UInt8(truncatingIfNeeded: count >> 24), UInt8(truncatingIfNeeded: count >> 16),
                UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count),
            ])
            var hashedSalt = [UInt8](SHA512.hash(data: countedSalt))

            var block = hash(hashedPass: hashedPass, hashedSalt: hashedSalt)
            var output = block

            if rounds > 1 {
                for _ in 1..<rounds {
                    hashedSalt = [UInt8](SHA512.hash(data: block))
                    block = hash(hashedPass: hashedPass, hashedSalt: hashedSalt)
                    for index in 0..<32 { output[index] ^= block[index] }
                }
            }

            amount = min(amount, remaining)
            var written = 0
            for index in 0..<amount {
                let destination = index * stride + Int(count - 1)
                if destination >= keyLength { break }
                key[destination] = output[index]
                written += 1
            }
            remaining -= written
            count += 1
        }
        return key
    }

    // MARK: bcrypt_hash

    private static let magic = Array("OxychromaticBlowfishSwatDynamite".utf8)

    private static func hash(hashedPass: [UInt8], hashedSalt: [UInt8]) -> [UInt8] {
        var state = Blowfish()
        state.expand(data: hashedSalt, key: hashedPass)
        for _ in 0..<64 {
            state.expandZero(key: hashedSalt)
            state.expandZero(key: hashedPass)
        }

        var words = [UInt32](repeating: 0, count: 8)
        var cursor = 0
        for index in 0..<8 { words[index] = Blowfish.streamWord(magic, &cursor) }

        for _ in 0..<64 {
            for pair in stride(from: 0, to: 8, by: 2) {
                var left = words[pair]
                var right = words[pair + 1]
                state.encipher(&left, &right)
                words[pair] = left
                words[pair + 1] = right
            }
        }

        // The result is serialised little-endian.
        var out = [UInt8](repeating: 0, count: 32)
        for index in 0..<8 {
            out[4 * index + 3] = UInt8(truncatingIfNeeded: words[index] >> 24)
            out[4 * index + 2] = UInt8(truncatingIfNeeded: words[index] >> 16)
            out[4 * index + 1] = UInt8(truncatingIfNeeded: words[index] >> 8)
            out[4 * index + 0] = UInt8(truncatingIfNeeded: words[index])
        }
        return out
    }
}

/// Blowfish cipher state with the Eksblowfish key schedule.
struct Blowfish {
    private var p: [UInt32]
    private var s: [UInt32]

    init() {
        let words = BlowfishConstants.words
        p = Array(words[0..<18])
        s = Array(words[18..<1042])
    }

    /// Reads four bytes big-endian, wrapping around the end of `bytes`.
    static func streamWord(_ bytes: [UInt8], _ cursor: inout Int) -> UInt32 {
        var word: UInt32 = 0
        for _ in 0..<4 {
            if cursor >= bytes.count { cursor = 0 }
            word = (word << 8) | UInt32(bytes[cursor])
            cursor += 1
        }
        return word
    }

    @inline(__always)
    private func f(_ x: UInt32) -> UInt32 {
        let a = s[Int(x >> 24)]
        let b = s[256 + Int((x >> 16) & 0xff)]
        let c = s[512 + Int((x >> 8) & 0xff)]
        let d = s[768 + Int(x & 0xff)]
        return ((a &+ b) ^ c) &+ d
    }

    mutating func encipher(_ left: inout UInt32, _ right: inout UInt32) {
        var xl = left
        var xr = right
        xl ^= p[0]
        var round = 1
        while round <= 16 {
            xr ^= f(xl) ^ p[round]
            xl ^= f(xr) ^ p[round + 1]
            round += 2
        }
        left = xr ^ p[17]
        right = xl
    }

    /// `Blowfish_expandstate`: mixes both a salt and a key into the state.
    mutating func expand(data: [UInt8], key: [UInt8]) {
        var cursor = 0
        for index in 0..<18 { p[index] ^= Self.streamWord(key, &cursor) }

        cursor = 0
        var left: UInt32 = 0
        var right: UInt32 = 0
        for index in stride(from: 0, to: 18, by: 2) {
            left ^= Self.streamWord(data, &cursor)
            right ^= Self.streamWord(data, &cursor)
            encipher(&left, &right)
            p[index] = left
            p[index + 1] = right
        }
        for box in 0..<4 {
            for index in stride(from: 0, to: 256, by: 2) {
                left ^= Self.streamWord(data, &cursor)
                right ^= Self.streamWord(data, &cursor)
                encipher(&left, &right)
                s[box * 256 + index] = left
                s[box * 256 + index + 1] = right
            }
        }
    }

    /// `Blowfish_expand0state`: mixes only a key into the state.
    mutating func expandZero(key: [UInt8]) {
        var cursor = 0
        for index in 0..<18 { p[index] ^= Self.streamWord(key, &cursor) }

        var left: UInt32 = 0
        var right: UInt32 = 0
        for index in stride(from: 0, to: 18, by: 2) {
            encipher(&left, &right)
            p[index] = left
            p[index + 1] = right
        }
        for box in 0..<4 {
            for index in stride(from: 0, to: 256, by: 2) {
                encipher(&left, &right)
                s[box * 256 + index] = left
                s[box * 256 + index + 1] = right
            }
        }
    }
}
