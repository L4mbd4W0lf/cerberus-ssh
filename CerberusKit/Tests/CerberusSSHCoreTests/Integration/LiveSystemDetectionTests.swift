import Testing
import Foundation
import CerberusModels
import CerberusVault
@testable import CerberusSSHCore

/// The probe that finds out what a server runs, over a real SSH exec channel.
@Suite("Detecting the server's system, live", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveSystemDetectionTests {
    @Test("The server this test runs on is found, and by the same system the machine says it is")
    func detectsThisMachine() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false, sftp: false))
        defer { server.stop() }
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }
        )
        try await connection.connect(openShell: false)
        defer { Task { await connection.disconnect() } }

        let found = await connection.executor.detectSystem()
        #if os(macOS)
        #expect(found?.os == .macos)
        #else
        #expect(found != nil)
        #endif
    }
}
