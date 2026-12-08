import Testing
import Foundation
import SwiftData
import CerberusModels
@testable import CerberusVault

@Suite("Vault keys", .serialized)
@MainActor
struct VaultKeyTests {
    private func makeContext() throws -> ModelContext {
        ModelContext(try CerberusSchema.localContainer(inMemory: true))
    }

    private func makeVault() async throws -> Vault {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        return vault
    }

    // MARK: Generated keys are real OpenSSH keys

    @Test("Every generated key parses back to the same public key", arguments: SSHKeyAlgorithm.allCases)
    func generatedRoundTrip(_ algorithm: SSHKeyAlgorithm) throws {
        let key = try SSHKeyGenerator.generate(algorithm, comment: "me@mac")
        let parsed = try OpenSSHKeyParser.parse(pem: key.privateKeyPEM)
        #expect(parsed.publicKeyBlob == key.publicKeyBlob)
        #expect(parsed.fingerprintSHA256 == key.fingerprintSHA256)
        #expect(parsed.algorithm == algorithm.wireName)
        #expect(parsed.comment == "me@mac")
        #expect(key.fingerprintSHA256.hasPrefix("SHA256:"))
    }

    @Test("Two generated keys are never the same")
    func distinct() throws {
        let a = try SSHKeyGenerator.generate(.ed25519), b = try SSHKeyGenerator.generate(.ed25519)
        #expect(a.fingerprintSHA256 != b.fingerprintSHA256)
        #expect(a.privateKeyPEM != b.privateKeyPEM)
    }

    @Test("The file has OpenSSH's shape: markers and 70-column lines")
    func fileShape() throws {
        let lines = try SSHKeyGenerator.generate(.ecdsaP384).privateKeyPEM.split(separator: "\n")
        #expect(lines.first == "-----BEGIN OPENSSH PRIVATE KEY-----")
        #expect(lines.last == "-----END OPENSSH PRIVATE KEY-----")
        #expect(lines.dropFirst().dropLast().dropLast().allSatisfy { $0.count == 70 })
    }

    /// The decisive check: OpenSSH itself must accept what we write, and agree about the key.
    @Test("ssh-keygen reads generated keys and reports the same fingerprint and public key",
          arguments: SSHKeyAlgorithm.allCases)
    func sshKeygenAgrees(_ algorithm: SSHKeyAlgorithm) throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { return }
        let key = try SSHKeyGenerator.generate(algorithm, comment: "interop")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("keygen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("id")
        try key.privateKeyPEM.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        func run(_ arguments: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = arguments
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        #expect(try run(["-l", "-f", file.path]).contains(key.fingerprintSHA256))
        let derived = try run(["-y", "-f", file.path]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Compare type and key; whether the comment is echoed is ssh-keygen's business.
        #expect(derived.split(separator: " ").prefix(2) == key.publicKeyLine.split(separator: " ").prefix(2))
    }

    // MARK: Public key lines

    @Test("A public key line parses and rejects a mismatched type")
    func publicLine() throws {
        let key = try SSHKeyGenerator.generate(.ed25519, comment: "a b")
        let parsed = try OpenSSHPublicKey.parse(key.publicKeyLine + "\n")
        #expect(parsed.blob == key.publicKeyBlob)
        #expect(parsed.comment == "a b")
        #expect(throws: VaultError.self) {
            try OpenSSHPublicKey.parse("ssh-rsa \(key.publicKeyBlob.base64EncodedString())")
        }
        #expect(throws: VaultError.self) { try OpenSSHPublicKey.parse("nonsense") }
    }

    // MARK: Service

    @Test("Generating stores a sealed key and a usable public line")
    func generate() async throws {
        let vault = try await makeVault(), context = try makeContext()
        let key = try await VaultKeyService.generateKey(name: "Deploy", algorithm: .ed25519, comment: "deploy", context: context, vault: vault)
        #expect(key.origin == .generated && key.algorithm == "ssh-ed25519")
        #expect(key.publicKeyLine.hasPrefix("ssh-ed25519 ") && key.publicKeyLine.hasSuffix(" deploy"))

        let item = try #require(try context.fetch(FetchDescriptor<VaultItem>()).first { $0.id == key.vaultItemID })
        let parsed = try await VaultItemBridge.privateKey(from: item, using: vault)
        #expect(parsed.fingerprintSHA256 == key.fingerprintSHA256)
        #expect(!item.ciphertext.isEmpty)
    }

    @Test("A key generated with a passphrase is protected in the file, and works either way it is remembered")
    func generateWithPassphrase() async throws {
        let vault = try await makeVault(), context = try makeContext()
        let remembered = try await VaultKeyService.generateKey(
            name: "R", algorithm: .ed25519, comment: "r", passphrase: "pw", remember: true, context: context, vault: vault)
        let forgotten = try await VaultKeyService.generateKey(
            name: "F", algorithm: .ed25519, comment: "f", passphrase: "pw", remember: false, context: context, vault: vault)
        #expect(remembered.isEncrypted && forgotten.isEncrypted)

        let items = try context.fetch(FetchDescriptor<VaultItem>())
        let a = try #require(items.first { $0.id == remembered.vaultItemID })
        let b = try #require(items.first { $0.id == forgotten.vaultItemID })
        let pemA = try #require(try await VaultItemBridge.reveal(a, using: vault).privateKeyPEM)
        #expect(try OpenSSHKeyParser.inspect(pem: pemA).isEncrypted)
        // Remembered: usable with no prompt. Forgotten: the vault cannot use it without the passphrase.
        #expect(try await VaultItemBridge.privateKey(from: a, using: vault).fingerprintSHA256 == remembered.fingerprintSHA256)
        await #expect(throws: VaultError.self) { _ = try await VaultItemBridge.privateKey(from: b, using: vault) }
        let pemB = try #require(try await VaultItemBridge.reveal(b, using: vault).privateKeyPEM)
        #expect(try OpenSSHKeyParser.parse(pem: pemB, passphrase: "pw").fingerprintSHA256 == forgotten.fingerprintSHA256)
    }

    @Test("Importing keeps the key, and a matching public file is accepted")
    func importKey() async throws {
        let vault = try await makeVault(), context = try makeContext()
        let source = try SSHKeyGenerator.generate(.ecdsaP256, comment: "old@laptop")
        let key = try await VaultKeyService.importKey(
            name: "Old laptop", privateKeyPEM: source.privateKeyPEM, passphrase: nil,
            publicKeyText: source.publicKeyLine, context: context, vault: vault
        )
        #expect(key.origin == .imported)
        #expect(key.fingerprintSHA256 == source.fingerprintSHA256)
        #expect(key.publicKeyLine == source.publicKeyLine)
    }

    @Test("A public file for a different key is refused, and nothing is stored")
    func mismatchedPublic() async throws {
        let vault = try await makeVault(), context = try makeContext()
        let a = try SSHKeyGenerator.generate(.ed25519), b = try SSHKeyGenerator.generate(.ed25519)
        await #expect(throws: VaultKeyError.publicKeyDoesNotMatch) {
            _ = try await VaultKeyService.importKey(
                name: "x", privateKeyPEM: a.privateKeyPEM, passphrase: nil,
                publicKeyText: b.publicKeyLine, context: context, vault: vault
            )
        }
        #expect(try context.fetch(FetchDescriptor<VaultKey>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<VaultItem>()).isEmpty)
    }

    @Test("Garbage and unsupported keys are refused")
    func badKey() async throws {
        let vault = try await makeVault(), context = try makeContext()
        await #expect(throws: VaultError.self) {
            _ = try await VaultKeyService.importKey(name: "x", privateKeyPEM: "hello", passphrase: nil, publicKeyText: nil, context: context, vault: vault)
        }
        #expect(try context.fetch(FetchDescriptor<VaultKey>()).isEmpty)
    }

    @Test("Key names are unique, however they are written")
    func uniqueNames() async throws {
        let vault = try await makeVault(), context = try makeContext()
        try await VaultKeyService.generateKey(name: "Prod", algorithm: .ed25519, comment: "", context: context, vault: vault)
        await #expect(throws: VaultKeyError.name(.taken(by: "Prod"))) {
            _ = try await VaultKeyService.generateKey(name: " prod ", algorithm: .ed25519, comment: "", context: context, vault: vault)
        }
        await #expect(throws: VaultKeyError.name(.empty)) {
            _ = try await VaultKeyService.generateKey(name: "  ", algorithm: .ed25519, comment: "", context: context, vault: vault)
        }
        #expect(try context.fetch(FetchDescriptor<VaultKey>()).count == 1)
    }

    @Test("Renaming keeps the rules")
    func rename() async throws {
        let vault = try await makeVault(), context = try makeContext()
        let a = try await VaultKeyService.generateKey(name: "A", algorithm: .ed25519, comment: "", context: context, vault: vault)
        try await VaultKeyService.generateKey(name: "B", algorithm: .ed25519, comment: "", context: context, vault: vault)
        try VaultKeyService.rename(a, to: "a", context: context)   // its own name, any case
        #expect(a.name == "a")
        #expect(throws: VaultKeyError.name(.taken(by: "B"))) { try VaultKeyService.rename(a, to: "b", context: context) }
    }

    @Test("A key in use can't be deleted; an unused one is removed with its secret")
    func delete() async throws {
        let vault = try await makeVault(), context = try makeContext()
        let key = try await VaultKeyService.generateKey(name: "K", algorithm: .ed25519, comment: "", context: context, vault: vault)
        let identity = Identity(name: "Ops", username: "root", kind: .privateKey)
        context.insert(identity)
        try VaultKeyService.assign(key, to: identity, context: context)
        try context.save()

        #expect(throws: VaultKeyError.inUse(identityNames: ["Ops"])) { try VaultKeyService.delete(key, context: context) }
        #expect(try context.fetch(FetchDescriptor<VaultItem>()).count == 1)

        identity.vaultKeyID = nil
        try VaultKeyService.delete(key, context: context)
        #expect(try context.fetch(FetchDescriptor<VaultKey>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<VaultItem>()).isEmpty)
    }

    @Test("Assigning a key drops the identity's own embedded key and copies the key's details")
    func assign() async throws {
        let vault = try await makeVault(), context = try makeContext()
        let own = try await VaultItemBridge.makeItem(for: .password("old"), using: vault)
        context.insert(own)
        let identity = Identity(name: "Ops", username: "root", kind: .password, vaultItemID: own.id)
        context.insert(identity)
        let key = try await VaultKeyService.generateKey(name: "K", algorithm: .ecdsaP256, comment: "", context: context, vault: vault)

        try VaultKeyService.assign(key, to: identity, context: context)
        try context.save()

        #expect(identity.kind == .privateKey && identity.vaultKeyID == key.id && identity.vaultItemID == nil)
        #expect(identity.keyAlgorithm == "ecdsa-sha2-nistp256")
        #expect(identity.publicKeyFingerprint == key.fingerprintSHA256)
        #expect(try context.fetch(FetchDescriptor<VaultItem>()).map(\.id) == [key.vaultItemID])
    }
}

/// RSA keys, which legacy servers need: OpenSSH's own formats and the old PEM forms.
@Suite("RSA keys", .serialized)
struct RSAKeyTests {
    private func keygen(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        try process.run()
        process.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    /// A key made by the real ssh-keygen in `format` ("RFC4716" is the new OpenSSH one).
    private func makeKey(bits: Int = 2048, format: String, passphrase: String = "") throws -> (pem: String, fingerprint: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rsa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("id").path
        _ = try keygen(["-q", "-t", "rsa", "-b", "\(bits)", "-m", format, "-N", passphrase, "-f", file])
        let pem = try String(contentsOfFile: file, encoding: .utf8)
        let fingerprint = try keygen(["-l", "-f", file]).split(separator: " ").dropFirst().first.map(String.init) ?? ""
        return (pem, fingerprint)
    }

    private var available: Bool { FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") }

    @Test("An RSA key in OpenSSH's new format is read, with the fingerprint ssh-keygen reports")
    func openSSHFormat() throws {
        guard available else { return }
        let key = try makeKey(format: "RFC4716")
        #expect(key.pem.contains("BEGIN OPENSSH PRIVATE KEY"))
        let parsed = try OpenSSHKeyParser.parse(pem: key.pem)
        #expect(parsed.algorithm == "ssh-rsa")
        #expect(parsed.fingerprintSHA256 == key.fingerprint)
        #expect(parsed.nioKey.isRSA)
        #expect(try OpenSSHKeyParser.inspect(pem: key.pem).algorithm == "ssh-rsa")
    }

    @Test("An old-style PEM RSA key (BEGIN RSA PRIVATE KEY) is read")
    func pkcs1() throws {
        guard available else { return }
        let key = try makeKey(format: "PEM")
        #expect(key.pem.contains("BEGIN RSA PRIVATE KEY"))
        let parsed = try OpenSSHKeyParser.parse(pem: key.pem)
        #expect(parsed.fingerprintSHA256 == key.fingerprint)
        #expect(try OpenSSHKeyParser.inspect(pem: key.pem).fingerprintSHA256 == key.fingerprint)
    }

    @Test("A PKCS#8 RSA key (BEGIN PRIVATE KEY) is read")
    func pkcs8() throws {
        guard available else { return }
        let key = try makeKey(format: "PKCS8")
        #expect(key.pem.contains("BEGIN PRIVATE KEY"))
        #expect(try OpenSSHKeyParser.parse(pem: key.pem).fingerprintSHA256 == key.fingerprint)
    }

    @Test("An RSA key with a passphrase in the new format needs it")
    func encryptedNewFormat() throws {
        guard available else { return }
        let key = try makeKey(format: "RFC4716", passphrase: "s3cret")
        #expect(try OpenSSHKeyParser.inspect(pem: key.pem).isEncrypted)
        #expect(throws: VaultError.passphraseRequired) { try OpenSSHKeyParser.parse(pem: key.pem) }
        #expect(try OpenSSHKeyParser.parse(pem: key.pem, passphrase: "s3cret").fingerprintSHA256 == key.fingerprint)
    }

    @Test("An RSA key protected the old PEM way is read with its passphrase")
    func encryptedPEM() throws {
        guard available else { return }
        let key = try makeKey(format: "PEM", passphrase: "s3cret")
        #expect(key.pem.contains("ENCRYPTED"))
        #expect(try OpenSSHKeyParser.inspect(pem: key.pem).isEncrypted)
        #expect(throws: VaultError.passphraseRequired) { try OpenSSHKeyParser.parse(pem: key.pem) }
        #expect(throws: VaultError.incorrectPassphrase) { try OpenSSHKeyParser.parse(pem: key.pem, passphrase: "wrong") }
        #expect(try OpenSSHKeyParser.parse(pem: key.pem, passphrase: "s3cret").fingerprintSHA256 == key.fingerprint)
    }

    @Test("The other old ciphers: AES-192, AES-256 and 3DES", arguments: ["-aes192", "-aes256", "-des3"])
    func otherCiphers(_ flag: String) throws {
        let openssl = "/usr/bin/openssl"
        guard available, FileManager.default.isExecutableFile(atPath: openssl) else { return }
        let plain = try makeKey(format: "PEM")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rsaold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
        try plain.pem.write(to: input, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: openssl)
        process.arguments = ["rsa", "-in", input.path, flag, "-passout", "pass:hunter2", "-out", output.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let encrypted = try String(contentsOf: output, encoding: .utf8)
        #expect(encrypted.contains("DEK-Info"))
        #expect(try OpenSSHKeyParser.parse(pem: encrypted, passphrase: "hunter2").fingerprintSHA256 == plain.fingerprint)
    }

    @Test("Importing a key protected the old way gives a real fingerprint")
    @MainActor
    func importEncryptedPEM() async throws {
        guard available else { return }
        let key = try makeKey(format: "PEM", passphrase: "s3cret")
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        let metadata = try await vault.keyMetadata(pem: key.pem, passphrase: "s3cret")
        #expect(metadata.fingerprintSHA256 == key.fingerprint)
        #expect(metadata.isEncrypted)
        await #expect(throws: VaultError.incorrectPassphrase) { _ = try await vault.keyMetadata(pem: key.pem, passphrase: "nope") }
    }

    @Test("The vault imports a legacy encrypted RSA key and keeps it usable")
    @MainActor
    func serviceImportsLegacy() async throws {
        guard available else { return }
        let key = try makeKey(format: "PEM", passphrase: "s3cret")
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        let context = ModelContext(try CerberusSchema.localContainer(inMemory: true))

        let stored = try await VaultKeyService.importKey(
            name: "Old RSA", privateKeyPEM: key.pem, passphrase: "s3cret", publicKeyText: nil, context: context, vault: vault
        )
        #expect(stored.fingerprintSHA256 == key.fingerprint && stored.algorithm == "ssh-rsa" && stored.isEncrypted)
        #expect(stored.publicKeyLine.hasPrefix("ssh-rsa "))

        let item = try #require(try context.fetch(FetchDescriptor<VaultItem>()).first)
        #expect(try await VaultItemBridge.privateKey(from: item, using: vault).fingerprintSHA256 == key.fingerprint)

        await #expect(throws: VaultError.incorrectPassphrase) {
            _ = try await VaultKeyService.importKey(
                name: "Other", privateKeyPEM: key.pem, passphrase: "wrong", publicKeyText: nil, context: context, vault: vault
            )
        }
    }

    @Test("Generated RSA keys are read back, and the real ssh-keygen accepts them", arguments: [SSHKeyAlgorithm.rsa2048, .rsa3072])
    func generated(_ algorithm: SSHKeyAlgorithm) throws {
        guard available else { return }
        let key = try SSHKeyGenerator.generate(algorithm, comment: "legacy")
        let parsed = try OpenSSHKeyParser.parse(pem: key.privateKeyPEM)
        #expect(parsed.fingerprintSHA256 == key.fingerprintSHA256)
        #expect(parsed.comment == "legacy")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rsagen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("id")
        try key.privateKeyPEM.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try keygen(["-l", "-f", file.path]).contains(key.fingerprintSHA256))
        #expect(try keygen(["-y", "-f", file.path]).hasPrefix("ssh-rsa "))
    }

    /// A throwaway 512-bit key (made with `openssl genrsa 512`); nothing uses it.
    private let weakKey = """
    -----BEGIN RSA PRIVATE KEY-----
    MIIBPAIBAAJBAJvJWt1z0pDAau44Vx/pFi/CEkT0ZPEDREeES8K4Po9gEgVc6ZBf
    Ro3vQfz8/0C5KlXK9vwU76DKp00pyQ4GUSMCAwEAAQJBAJOK92DnUhS/+EYX3AQf
    6GBg6Jaf9H4CvwcQuAP6JV35f2dbwFvg51gL8LNlbYpP9ygLMNyDMb+zL+S8ic5F
    ARkCIQDPpB3dhVC1LsgFG/zJKJJzxmgVKjYprBP/TvTXD0Sr1wIhAMARlx0BIeXw
    gGaqlzUX2ihMwBYuSlzFTJbxX7e3snuVAiEAvGc0dhCGF6/367LmXnvCzuwC+tlP
    ReaOSoUQ4aZH8AcCIQCuOgai59kRFRXUi6B4J/fcIKsKM9l+x/aO4cubAsaj9QIg
    SWgexqu33Shkbi/wTnm2toWboC5sBJJNk/4vx2K7AYM=
    -----END RSA PRIVATE KEY-----
    """

    @Test("A key that is too short to trust is refused")
    func tooShort() {
        #expect(throws: VaultError.self) { try OpenSSHKeyParser.parse(pem: weakKey) }
        #expect(throws: VaultError.self) { try OpenSSHKeyParser.inspect(pem: weakKey) }
    }

    @Test("Something that is not a key is still refused")
    func garbage() {
        #expect(throws: VaultError.self) { try OpenSSHKeyParser.parse(pem: "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----") }
    }
}
