import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// RSA against a real OpenSSH server, for the legacy systems it is needed for: RSA user keys
/// with the SHA-2 and the old SHA-1 signatures, and RSA host keys the same way.
@Suite("RSA against a real server", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveRSATests {
    private func connection(
        _ server: SSHDFixture, pem: String, passphrase: String? = nil, verbosity: Int = 1
    ) throws -> SSHConnection {
        SSHConnection(
            target: ConnectionTarget(
                hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)
            ),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: pem, passphrase: passphrase)),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            verbosity: verbosity
        )
    }

    /// Connects, disconnects, and returns what the connection said about itself.
    private func log(of connection: SSHConnection) async throws -> String {
        let events = connection.events
        try await connection.connect()
        await connection.disconnect()
        var lines: [String] = []
        for await event in events { if case .diagnostic(let entry) = event { lines.append(entry.message) } }
        return lines.joined(separator: "\n")
    }

    private func rsaKey(_ server: SSHDFixture, bits: SSHKeyAlgorithm = .rsa2048) throws -> GeneratedKey {
        let key = try SSHKeyGenerator.generate(bits, comment: "rsa-test")
        try server.authorize(publicKeyLine: key.publicKeyLine)
        return key
    }

    @Test("An RSA user key signs in to a current server with rsa-sha2-512")
    func sha2Login() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let key = try rsaKey(server)
        let text = try await log(of: try connection(server, pem: key.privateKeyPEM))
        #expect(text.contains("Offering public key: rsa-sha2-512"), "\(text)")
        #expect(!text.contains("ssh-rsa (SHA-1)"), "\(text)")
    }

    @Test("A server that only takes SHA-1 signatures is reached by retrying with ssh-rsa")
    func sha1Login() async throws {
        // What an old server looks like: it knows `ssh-rsa` and nothing newer for user keys.
        let server = try #require(await SSHDFixture.start(extraConfig: "PubkeyAcceptedAlgorithms ssh-rsa"))
        defer { server.stop() }
        let key = try rsaKey(server)
        let text = try await log(of: try connection(server, pem: key.privateKeyPEM))
        #expect(text.contains("Offering public key: rsa-sha2-512"), "\(text)")
        #expect(text.contains("trying the older ssh-rsa (SHA-1) signature"), "\(text)")
        #expect(text.contains("Offering public key: ssh-rsa"), "\(text)")
    }

    @Test("A key that was never authorised is refused, after both signatures were tried")
    func unauthorised() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let key = try SSHKeyGenerator.generate(.rsa2048)   // not authorised
        let connection = try connection(server, pem: key.privateKeyPEM)
        await #expect(throws: (any Error).self) { try await connection.connect() }
        await connection.disconnect()
    }

    @Test("A server with only an RSA host key is reached with SHA-2 host key signatures")
    func rsaHostKeySHA2() async throws {
        let server = try #require(await SSHDFixture.start(hostKeyType: "rsa"))
        defer { server.stop() }
        let key = try rsaKey(server)
        _ = try await log(of: try connection(server, pem: key.privateKeyPEM))
    }

    @Test("An old server that signs its host key with SHA-1 (ssh-rsa) is reached too")
    func rsaHostKeySHA1() async throws {
        let server = try #require(await SSHDFixture.start(extraConfig: "HostKeyAlgorithms ssh-rsa", hostKeyType: "rsa"))
        defer { server.stop() }
        let key = try rsaKey(server)
        _ = try await log(of: try connection(server, pem: key.privateKeyPEM))
    }

    @Test("The whole legacy picture at once: RSA host key and RSA user key, both SHA-1 only")
    func fullyLegacy() async throws {
        let server = try #require(await SSHDFixture.start(
            extraConfig: "HostKeyAlgorithms ssh-rsa\nPubkeyAcceptedAlgorithms ssh-rsa", hostKeyType: "rsa"
        ))
        defer { server.stop() }
        let key = try rsaKey(server)
        let text = try await log(of: try connection(server, pem: key.privateKeyPEM))
        #expect(text.contains("Offering public key: ssh-rsa"), "\(text)")
    }

    @Test("RSA keys in the old PEM form, made by ssh-keygen itself, sign in")
    func pemKeysSignIn() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rsapem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        for format in ["PEM", "PKCS8", "RFC4716"] {
            let file = dir.appendingPathComponent("id-\(format)").path
            try SSHDFixture.run("/usr/bin/ssh-keygen", ["-q", "-t", "rsa", "-b", "2048", "-m", format, "-N", "", "-f", file])
            try server.authorize(publicKeyLine: String(contentsOfFile: file + ".pub", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
            let pem = try String(contentsOfFile: file, encoding: .utf8)
            _ = try await log(of: try connection(server, pem: pem))
        }
    }

    @Test("A passphrase-protected RSA key signs in")
    func encryptedKey() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rsaenc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("id").path
        try SSHDFixture.run("/usr/bin/ssh-keygen", ["-q", "-t", "rsa", "-b", "2048", "-N", "hunter2", "-f", file])
        try server.authorize(publicKeyLine: String(contentsOfFile: file + ".pub", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        let pem = try String(contentsOfFile: file, encoding: .utf8)
        _ = try await log(of: try connection(server, pem: pem, passphrase: "hunter2"))
    }
}
