import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// The older ciphers, MACs and Diffie-Hellman key exchange against a real OpenSSH server,
/// configured to offer only what a legacy server would.
@Suite("Legacy algorithms against a real server", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveLegacyAlgorithmTests {
    private func connection(_ server: SSHDFixture, pem: String? = nil) throws -> SSHConnection {
        SSHConnection(
            target: ConnectionTarget(
                hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                connectTimeout: .seconds(5), handshakeTimeout: .seconds(30)
            ),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: pem ?? server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            verbosity: 1
        )
    }

    /// Connects, has the server print a lot of numbers (many packets, so any slip in the cipher's
    /// counter or chaining shows), and checks every one arrived intact.
    private func run(_ extraConfig: String, hostKeyType: String = "ed25519", rsaUserKey: Bool = false) async throws {
        let server = try #require(await SSHDFixture.start(extraConfig: extraConfig, hostKeyType: hostKeyType))
        defer { server.stop() }
        var pem: String?
        if rsaUserKey {
            let key = try SSHKeyGenerator.generate(.rsa2048)
            try server.authorize(publicKeyLine: key.publicKeyLine)
            pem = key.privateKeyPEM
        }
        let connection = try connection(server, pem: pem)
        try await connection.connect()

        try await connection.send(Array("seq 1 4000; echo DONE-MARKER\n".utf8))
        var text = ""
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline, !text.contains("4000\r\nDONE-MARKER") && !text.contains("4000\nDONE-MARKER") {
            text += String(decoding: connection.output.drain(), as: UTF8.self)
            try? await Task.sleep(for: .milliseconds(10))
        }
        await connection.disconnect()

        let numbers = text.split(whereSeparator: \.isNewline).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        #expect(numbers == Array(1...4000), "output was damaged or incomplete (\(numbers.count) numbers)")
    }

    // MARK: Ciphers and MACs (key exchange stays modern)

    @Test("AES-128-CTR with HMAC-SHA-256")
    func ctr128() async throws { try await run("Ciphers aes128-ctr\nMACs hmac-sha2-256") }

    @Test("AES-192-CTR with HMAC-SHA-512")
    func ctr192() async throws { try await run("Ciphers aes192-ctr\nMACs hmac-sha2-512") }

    @Test("AES-256-CTR with HMAC-SHA-1")
    func ctr256() async throws { try await run("Ciphers aes256-ctr\nMACs hmac-sha1") }

    @Test("Encrypt-then-MAC: AES-256-CTR with HMAC-SHA-512-ETM")
    func ctrETM() async throws { try await run("Ciphers aes256-ctr\nMACs hmac-sha2-512-etm@openssh.com") }

    @Test("Encrypt-then-MAC with SHA-1: AES-128-CTR")
    func ctrSHA1ETM() async throws { try await run("Ciphers aes128-ctr\nMACs hmac-sha1-etm@openssh.com") }

    @Test("AES-128-CBC with HMAC-SHA-256")
    func cbc128() async throws { try await run("Ciphers aes128-cbc\nMACs hmac-sha2-256") }

    @Test("AES-256-CBC with HMAC-SHA-1")
    func cbc256() async throws { try await run("Ciphers aes256-cbc\nMACs hmac-sha1") }

    @Test("AES-192-CBC, encrypt-then-MAC")
    func cbcETM() async throws { try await run("Ciphers aes192-cbc\nMACs hmac-sha2-256-etm@openssh.com") }

    // MARK: Diffie-Hellman key exchange (ciphers stay modern)

    @Test("diffie-hellman-group14-sha256")
    func group14SHA256() async throws { try await run("KexAlgorithms diffie-hellman-group14-sha256") }

    @Test("diffie-hellman-group14-sha1")
    func group14SHA1() async throws { try await run("KexAlgorithms diffie-hellman-group14-sha1") }

    // MARK: A whole legacy server

    @Test("An old server: DH group 14 with SHA-1, AES-128-CTR, HMAC-SHA-1, an RSA host key and an RSA user key")
    func wholeLegacyServer() async throws {
        try await run(
            "KexAlgorithms diffie-hellman-group14-sha1\nCiphers aes128-ctr\nMACs hmac-sha1\n"
                + "HostKeyAlgorithms ssh-rsa\nPubkeyAcceptedAlgorithms ssh-rsa",
            hostKeyType: "rsa", rsaUserKey: true
        )
    }

    @Test("The same with CBC and the SHA-2 key exchange")
    func legacyCBC() async throws {
        try await run(
            "KexAlgorithms diffie-hellman-group14-sha256\nCiphers aes256-cbc\nMACs hmac-sha2-256\nHostKeyAlgorithms rsa-sha2-256",
            hostKeyType: "rsa", rsaUserKey: true
        )
    }
}
