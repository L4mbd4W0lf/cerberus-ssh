import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// A key generated into the vault must actually sign in to a real OpenSSH server.
@Suite("Generated keys against a real server", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveGeneratedKeyTests {
    @Test("A generated key authenticates", arguments: SSHKeyAlgorithm.allCases)
    func generatedKeySignsIn(_ algorithm: SSHKeyAlgorithm) async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }

        let key = try SSHKeyGenerator.generate(algorithm, comment: "cerberus-test")
        try server.authorize(publicKeyLine: key.publicKeyLine)

        let connection = SSHConnection(
            target: ConnectionTarget(
                hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)
            ),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: key.privateKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true }
        )
        try await connection.connect()
        await connection.disconnect()
    }

    @Test("A key that was never authorised is rejected, so the test above proves something")
    func unauthorisedKeyFails() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let key = try SSHKeyGenerator.generate(.ed25519)
        let connection = SSHConnection(
            target: ConnectionTarget(
                hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)
            ),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: key.privateKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true }
        )
        await #expect(throws: (any Error).self) { try await connection.connect() }
        await connection.disconnect()
    }
}
