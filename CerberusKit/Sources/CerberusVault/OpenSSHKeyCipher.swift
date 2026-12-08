import Foundation
import CommonCrypto

/// Decrypts the private section of an encrypted `openssh-key-v1` file.
///
/// Supports the AES ciphers `ssh-keygen` produces: `aes{128,192,256}-ctr` (the
/// default is aes256-ctr) and `aes{128,192,256}-cbc`. `chacha20-poly1305@openssh.com`
/// (`ssh-keygen -Z`) is rejected explicitly rather than mis-decoded.
enum OpenSSHKeyCipher {
    struct Spec {
        var keyLength: Int
        var ivLength: Int
        var isCTR: Bool
    }

    static func spec(for name: String) throws -> Spec {
        switch name {
        case "aes128-ctr": Spec(keyLength: 16, ivLength: 16, isCTR: true)
        case "aes192-ctr": Spec(keyLength: 24, ivLength: 16, isCTR: true)
        case "aes256-ctr": Spec(keyLength: 32, ivLength: 16, isCTR: true)
        case "aes128-cbc": Spec(keyLength: 16, ivLength: 16, isCTR: false)
        case "aes192-cbc": Spec(keyLength: 24, ivLength: 16, isCTR: false)
        case "aes256-cbc": Spec(keyLength: 32, ivLength: 16, isCTR: false)
        default: throw VaultError.unsupportedCipher(name)
        }
    }

    /// Derives the cipher key and IV with bcrypt-pbkdf and decrypts `section`.
    static func decrypt(
        section: Data,
        cipherName: String,
        kdfName: String,
        kdfOptions: Data,
        passphrase: String
    ) throws -> Data {
        guard kdfName == "bcrypt" else { throw VaultError.unsupportedKDF(kdfName) }
        let spec = try spec(for: cipherName)

        var options = SSHWireReader(kdfOptions)
        let salt = Array(try options.readString())
        let rounds = try options.readUInt32()
        guard rounds >= 1, rounds <= 1_000_000 else {
            throw VaultError.malformedKey("implausible bcrypt round count \(rounds)")
        }
        guard section.count % 16 == 0, !section.isEmpty else {
            throw VaultError.malformedKey("encrypted section is not a whole number of cipher blocks")
        }

        let material = try BcryptPBKDF.derive(
            passphrase: Array(passphrase.utf8),
            salt: salt,
            rounds: Int(rounds),
            keyLength: spec.keyLength + spec.ivLength
        )
        var key = Array(material[0..<spec.keyLength])
        let iv = Array(material[spec.keyLength...])
        defer { SecretWipe.zero(&key) }

        return try spec.isCTR
            ? ctr(section, key: key, iv: iv)
            : cbc(section, key: key, iv: iv)
    }

    /// The reverse of ``decrypt(section:cipherName:kdfName:kdfOptions:passphrase:)``, for aes-ctr (what
    /// `ssh-keygen` writes). CTR runs the same either way, so this shares its code.
    static func encrypt(section: Data, cipherName: String, salt: [UInt8], rounds: Int, passphrase: String) throws -> Data {
        let spec = try spec(for: cipherName)
        guard spec.isCTR else { throw VaultError.unsupportedCipher(cipherName) }
        var material = try BcryptPBKDF.derive(
            passphrase: Array(passphrase.utf8), salt: salt, rounds: rounds, keyLength: spec.keyLength + spec.ivLength
        )
        defer { SecretWipe.zero(&material) }
        return try ctr(section, key: Array(material[0..<spec.keyLength]), iv: Array(material[spec.keyLength...]))
    }

    private static func ctr(_ input: Data, key: [UInt8], iv: [UInt8]) throws -> Data {
        var cryptor: CCCryptorRef?
        let created = CCCryptorCreateWithMode(
            CCOperation(kCCDecrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding), iv, key, key.count, nil, 0, 0,
            CCModeOptions(kCCModeOptionCTR_BE), &cryptor
        )
        guard created == kCCSuccess, let cryptor else {
            throw VaultError.malformedKey("could not initialise AES-CTR")
        }
        defer { CCCryptorRelease(cryptor) }

        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = input.withUnsafeBytes {
            CCCryptorUpdate(cryptor, $0.baseAddress, input.count, &output, output.count, &moved)
        }
        defer { SecretWipe.zero(&output) }
        guard status == kCCSuccess, moved == input.count else {
            throw VaultError.malformedKey("AES-CTR decryption failed")
        }
        return Data(output)
    }

    private static func cbc(_ input: Data, key: [UInt8], iv: [UInt8]) throws -> Data {
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = input.withUnsafeBytes {
            CCCrypt(
                CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                key, key.count, iv, $0.baseAddress, input.count,
                &output, output.count, &moved
            )
        }
        defer { SecretWipe.zero(&output) }
        guard status == kCCSuccess, moved == input.count else {
            throw VaultError.malformedKey("AES-CBC decryption failed")
        }
        return Data(output)
    }
}
