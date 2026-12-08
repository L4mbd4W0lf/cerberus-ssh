import Testing
import Foundation
@testable import CerberusVault

@Suite("OpenSSH private key parsing")
struct OpenSSHKeyParserTests {
    @Test(
        "Supported key types parse and match the fingerprint ssh-keygen reports",
        arguments: [
            (KeyFixtures.ed25519Private, "ssh-ed25519", KeyFixtures.ed25519Fingerprint),
            (KeyFixtures.ecdsaP256Private, "ecdsa-sha2-nistp256", KeyFixtures.ecdsaP256Fingerprint),
            (KeyFixtures.ecdsaP384Private, "ecdsa-sha2-nistp384", KeyFixtures.ecdsaP384Fingerprint),
            (KeyFixtures.ecdsaP521Private, "ecdsa-sha2-nistp521", KeyFixtures.ecdsaP521Fingerprint),
        ]
    )
    func parsesSupportedKeys(pem: String, algorithm: String, fingerprint: String) throws {
        let parsed = try OpenSSHKeyParser.parse(pem: pem)

        #expect(parsed.algorithm == algorithm)
        #expect(parsed.fingerprintSHA256 == fingerprint)
        // The public key derived from the private half must match the embedded one.
        #expect(SSHFingerprint.sha256(of: parsed.nioKey.publicKey) == fingerprint)
    }

    @Test("The comment is recovered")
    func recoversComment() throws {
        let parsed = try OpenSSHKeyParser.parse(pem: KeyFixtures.ed25519Private)
        #expect(parsed.comment == "cerberus-test-ed25519")
    }

    @Test("Inspection reads metadata without needing the passphrase")
    func inspectEncryptedKey() throws {
        let metadata = try OpenSSHKeyParser.inspect(pem: KeyFixtures.ed25519EncryptedPrivate)

        #expect(metadata.isEncrypted)
        #expect(metadata.algorithm == "ssh-ed25519")
        #expect(metadata.kdf == "bcrypt")
        #expect(metadata.fingerprintSHA256 == KeyFixtures.ed25519EncryptedFingerprint)
    }

    @Test("Inspection of an unencrypted key reports it as such")
    func inspectPlainKey() throws {
        let metadata = try OpenSSHKeyParser.inspect(pem: KeyFixtures.ed25519Private)

        #expect(metadata.isEncrypted == false)
        #expect(metadata.cipher == "none")
        #expect(metadata.comment == "cerberus-test-ed25519")
    }

    @Test("An encrypted key with no passphrase asks for one")
    func encryptedKeyWithoutPassphrase() {
        #expect(throws: VaultError.passphraseRequired) {
            _ = try OpenSSHKeyParser.parse(pem: KeyFixtures.ed25519EncryptedPrivate)
        }
    }

    @Test("An RSA key is read, and signs with RSA")
    func rsaIsRead() throws {
        let parsed = try OpenSSHKeyParser.parse(pem: KeyFixtures.rsaPrivate)
        #expect(parsed.algorithm == "ssh-rsa")
        #expect(parsed.nioKey.isRSA)
        #expect(parsed.fingerprintSHA256 == KeyFixtures.rsaFingerprint)
    }

    @Test("A public key file is not mistaken for a private key")
    func publicKeyRejected() {
        #expect(throws: VaultError.unsupportedKeyFormat("not an OpenSSH private key")) {
            _ = try OpenSSHKeyParser.parse(pem: KeyFixtures.ed25519Public)
        }
    }

    @Test("A damaged old-style PEM key is rejected as damaged")
    func legacyPEMDamaged() {
        let pem = """
        -----BEGIN RSA PRIVATE KEY-----
        MIIEogIBAAKCAQEA
        -----END RSA PRIVATE KEY-----
        """
        #expect(throws: VaultError.self) { _ = try OpenSSHKeyParser.parse(pem: pem) }
    }

    @Test("Truncated key data is rejected, not read out of bounds")
    func truncatedKey() {
        var lines = KeyFixtures.ed25519Private.components(separatedBy: "\n")
        lines.remove(at: 3)
        #expect(throws: VaultError.self) {
            _ = try OpenSSHKeyParser.parse(pem: lines.joined(separator: "\n"))
        }
    }

    @Test("Garbage in the base64 body is rejected")
    func corruptBody() {
        let pem = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        bm90LWFuLW9wZW5zc2gta2V5
        -----END OPENSSH PRIVATE KEY-----
        """
        #expect(throws: VaultError.malformedKey("missing openssh-key-v1 magic")) {
            _ = try OpenSSHKeyParser.parse(pem: pem)
        }
    }

    @Test("Surrounding whitespace is tolerated")
    func toleratesWhitespace() throws {
        let padded = "\n\n  " + KeyFixtures.ed25519Private + "  \n\n"
        let parsed = try OpenSSHKeyParser.parse(pem: padded)
        #expect(parsed.fingerprintSHA256 == KeyFixtures.ed25519Fingerprint)
    }

    private func captureError(_ body: () throws -> some Any) -> VaultError? {
        do {
            _ = try body()
            return nil
        } catch let error as VaultError {
            return error
        } catch {
            return nil
        }
    }
}

@Suite("Fingerprints")
struct SSHFingerprintTests {
    @Test("Public keys fingerprint the same way ssh-keygen does")
    func matchesSSHKeygen() throws {
        let key = try NIOSSHPublicKeyFixture.make(KeyFixtures.ed25519Public)
        #expect(SSHFingerprint.sha256(of: key) == KeyFixtures.ed25519Fingerprint)
        #expect(SSHFingerprint.keyType(of: key) == "ssh-ed25519")
    }

    @Test("A wire blob round-trips through the trust store representation")
    func wireBlobRoundTrip() throws {
        let key = try NIOSSHPublicKeyFixture.make(KeyFixtures.ecdsaP384Public)
        let blob = SSHFingerprint.wireBlob(of: key)
        let rebuilt = try SSHFingerprint.publicKey(
            fromWireBlob: blob,
            keyType: SSHFingerprint.keyType(of: key)
        )
        #expect(rebuilt == key)
    }

    // MARK: Padding

    /// Rebuilds the file with the private section changed by `edit` (the file is not encrypted, so it can be).
    private func pem(editing source: String, _ edit: (inout [UInt8]) -> Void) throws -> String {
        var container = try OpenSSHKeyParser.decodeContainer(pem: source)
        var section = Array(container.privateSection)
        edit(&section)
        container.privateSection = Data(section)
        var file = SSHWireWriter()
        file.append(bytes: OpenSSHKeyParser.magic)
        file.writeString(container.cipherName); file.writeString(container.kdfName); file.writeString(container.kdfOptions)
        file.writeUInt32(1)
        file.writeString(container.publicKeyBlob)
        file.writeString(container.privateSection)
        return OpenSSHKeyRewrapper.armoured(file.data)
    }

    @Test("Padding that does not count 1, 2, 3… is refused as a damaged file")
    func badPadding() throws {
        // A comment of the right length makes the section need padding (it is a multiple of 8 only by luck).
        var source: String?
        for length in 0..<8 {
            let candidate = try SSHKeyGenerator.generate(.ed25519, comment: String(repeating: "c", count: length)).privateKeyPEM
            let section = try OpenSSHKeyParser.decodeContainer(pem: candidate).privateSection
            let decoded = try OpenSSHKeyParser.decodePrivateSection(section, wasEncrypted: false)
            if section.count > decoded.bodyLength { source = candidate; break }
        }
        let pemText = try #require(source, "no comment length gave a section with padding")
        let section = Array(try OpenSSHKeyParser.decodeContainer(pem: pemText).privateSection)
        let damaged = try pem(editing: pemText) { $0[section.count - 1] ^= 0x55 }
        #expect(throws: VaultError.self) { try OpenSSHKeyParser.parse(pem: damaged) }
        // Untouched, and rebuilt unchanged by the helper, it is fine.
        _ = try OpenSSHKeyParser.parse(pem: pemText)
        _ = try OpenSSHKeyParser.parse(pem: try pem(editing: pemText) { _ in })
    }

    @Test("Our own writers' padding is accepted, for every algorithm and with a passphrase")
    func ownPaddingIsAccepted() throws {
        for algorithm in [SSHKeyAlgorithm.ed25519, .ecdsaP256, .ecdsaP384, .rsa2048] {
            let key = try SSHKeyGenerator.generate(algorithm, comment: String(repeating: "c", count: Int.random(in: 0...20)))
            _ = try OpenSSHKeyParser.parse(pem: key.privateKeyPEM)
            let protected = try OpenSSHKeyRewrapper.rewrap(pem: key.privateKeyPEM, oldPassphrase: nil, newPassphrase: "pw")
            _ = try OpenSSHKeyParser.parse(pem: protected, passphrase: "pw")
        }
    }
}
