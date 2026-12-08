import Testing
import Foundation
@testable import CerberusVault

@Suite("Changing a key's passphrase")
struct KeyPassphraseChangeTests {
    @Test("a key without a passphrase gets one, and it opens with it")
    func addsAPassphrase() throws {
        let protected = try OpenSSHKeyRewrapper.rewrap(pem: KeyFixtures.ed25519Private, oldPassphrase: nil, newPassphrase: "s3cret")
        let info = try OpenSSHKeyParser.inspect(pem: protected)
        #expect(info.isEncrypted)
        #expect(info.cipher == "aes256-ctr" && info.kdf == "bcrypt")
        #expect(info.fingerprintSHA256 == KeyFixtures.ed25519Fingerprint)
        let key = try OpenSSHKeyParser.parse(pem: protected, passphrase: "s3cret")
        #expect(key.fingerprintSHA256 == KeyFixtures.ed25519Fingerprint)
        #expect(key.comment == "cerberus-test-ed25519")
        #expect(throws: VaultError.self) { try OpenSSHKeyParser.parse(pem: protected, passphrase: "wrong") }
        #expect(throws: VaultError.self) { try OpenSSHKeyParser.parse(pem: protected, passphrase: nil) }
    }

    @Test("a passphrase is replaced, and removed")
    func replacesAndRemoves() throws {
        let one = try OpenSSHKeyRewrapper.rewrap(pem: KeyFixtures.ecdsaP256Private, oldPassphrase: nil, newPassphrase: "one")
        let two = try OpenSSHKeyRewrapper.rewrap(pem: one, oldPassphrase: "one", newPassphrase: "two")
        #expect(throws: VaultError.self) { try OpenSSHKeyParser.parse(pem: two, passphrase: "one") }
        #expect(try OpenSSHKeyParser.parse(pem: two, passphrase: "two").fingerprintSHA256 == KeyFixtures.ecdsaP256Fingerprint)
        let none = try OpenSSHKeyRewrapper.rewrap(pem: two, oldPassphrase: "two", newPassphrase: "")
        #expect(try OpenSSHKeyParser.inspect(pem: none).isEncrypted == false)
        #expect(try OpenSSHKeyParser.parse(pem: none).fingerprintSHA256 == KeyFixtures.ecdsaP256Fingerprint)
    }

    @Test("the old passphrase is checked")
    func needsTheOldPassphrase() throws {
        let fixture = EncryptedKeyFixtures.ed25519AES256CTR
        #expect(throws: VaultError.passphraseRequired) {
            try OpenSSHKeyRewrapper.rewrap(pem: fixture.private, oldPassphrase: nil, newPassphrase: "x")
        }
        #expect(throws: VaultError.incorrectPassphrase) {
            try OpenSSHKeyRewrapper.rewrap(pem: fixture.private, oldPassphrase: "nope", newPassphrase: "x")
        }
        let changed = try OpenSSHKeyRewrapper.rewrap(pem: fixture.private, oldPassphrase: EncryptedKeyFixtures.passphrase, newPassphrase: "x")
        _ = try OpenSSHKeyParser.parse(pem: changed, passphrase: "x")
    }

    @Test("the file stays valid for OpenSSH itself")
    func opensshReadsIt() throws {
        let tool = "/usr/bin/ssh-keygen"
        guard FileManager.default.isExecutableFile(atPath: tool) else { return }
        let protected = try OpenSSHKeyRewrapper.rewrap(pem: KeyFixtures.ed25519Private, oldPassphrase: nil, newPassphrase: "s3cret")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rewrap-\(UUID().uuidString)")
        try protected.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        defer { try? FileManager.default.removeItem(at: file) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-y", "-P", "s3cret", "-f", file.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(text.contains(KeyFixtures.ed25519Public.split(separator: " ")[1]))
    }
}
