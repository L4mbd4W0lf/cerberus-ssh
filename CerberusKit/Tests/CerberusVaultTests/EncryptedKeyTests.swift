import Testing
import Foundation
@testable import CerberusVault

@Suite("Encrypted private keys")
struct EncryptedKeyTests {
    private typealias Fixture = (private: String, publicKey: String)

    private func fingerprint(ofPublicKeyLine line: String) throws -> String {
        let blob = try #require(Data(base64Encoded: String(line.split(separator: " ")[1])))
        return SSHFingerprint.sha256(ofPublicKeyBlob: blob)
    }

    private func expectDecrypts(_ fixture: Fixture, algorithm: String) throws {
        let key = try OpenSSHKeyParser.parse(
            pem: fixture.private, passphrase: EncryptedKeyFixtures.passphrase
        )
        #expect(key.algorithm == algorithm)
        #expect(key.fingerprintSHA256 == (try fingerprint(ofPublicKeyLine: fixture.publicKey)))
    }

    // The fixtures were encrypted by OpenSSH itself, so a successful decrypt proves
    // the Blowfish constants, bcrypt_pbkdf, and the cipher plumbing are all correct.

    @Test("aes256-ctr, the ssh-keygen default")
    func aes256ctr() throws {
        try expectDecrypts(EncryptedKeyFixtures.ed25519AES256CTR, algorithm: "ssh-ed25519")
    }

    @Test("aes128-ctr")
    func aes128ctr() throws {
        try expectDecrypts(EncryptedKeyFixtures.ed25519AES128CTR, algorithm: "ssh-ed25519")
    }

    @Test("aes256-cbc")
    func aes256cbc() throws {
        try expectDecrypts(EncryptedKeyFixtures.ed25519AES256CBC, algorithm: "ssh-ed25519")
    }

    @Test("An ECDSA key with a different round count")
    func ecdsa() throws {
        try expectDecrypts(EncryptedKeyFixtures.ecdsaP256AES256CTR, algorithm: "ecdsa-sha2-nistp256")
    }

    @Test("A wrong passphrase is reported as such, not as a corrupt key")
    func wrongPassphrase() {
        #expect(throws: VaultError.incorrectPassphrase) {
            _ = try OpenSSHKeyParser.parse(
                pem: EncryptedKeyFixtures.ed25519AES256CTR.private, passphrase: "wrong"
            )
        }
    }

    @Test("A missing passphrase asks for one")
    func missingPassphrase() {
        #expect(throws: VaultError.passphraseRequired) {
            _ = try OpenSSHKeyParser.parse(pem: EncryptedKeyFixtures.ed25519AES256CTR.private)
        }
    }

    @Test("Ciphers that are not supported are named, not mis-decoded")
    func unsupportedCipher() {
        #expect(throws: VaultError.unsupportedCipher("chacha20-poly1305@openssh.com")) {
            _ = try OpenSSHKeyParser.parse(
                pem: EncryptedKeyFixtures.ed25519ChaCha.private, passphrase: "x"
            )
        }
    }

    @Test("Inspecting an encrypted key still works without the passphrase")
    func inspectWithoutPassphrase() throws {
        let metadata = try OpenSSHKeyParser.inspect(pem: EncryptedKeyFixtures.ed25519AES256CTR.private)
        #expect(metadata.isEncrypted)
        #expect(metadata.fingerprintSHA256
            == (try fingerprint(ofPublicKeyLine: EncryptedKeyFixtures.ed25519AES256CTR.publicKey)))
    }

    @Test("An RSA key is accepted at inspection")
    func rsaAcceptedAtImport() throws {
        #expect(try OpenSSHKeyParser.inspect(pem: KeyFixtures.rsaPrivate).algorithm == "ssh-rsa")
    }

    @Test("bcrypt-pbkdf rejects degenerate parameters")
    func degenerateParameters() {
        #expect(throws: VaultError.self) {
            _ = try BcryptPBKDF.derive(passphrase: [], salt: [1], rounds: 1, keyLength: 32)
        }
        #expect(throws: VaultError.self) {
            _ = try BcryptPBKDF.derive(passphrase: [1], salt: [1], rounds: 0, keyLength: 32)
        }
    }

    @Test("Blowfish constants have the published endpoints")
    func constants() {
        let words = BlowfishConstants.words
        #expect(words.count == 1042)
        #expect(words[0] == 0x243F6A88)       // P[0]
        #expect(words[18] == 0xD1310BA6)      // S0[0]
        #expect(words[1041] == 0x3AC372E6)    // S3[255]
    }
}
