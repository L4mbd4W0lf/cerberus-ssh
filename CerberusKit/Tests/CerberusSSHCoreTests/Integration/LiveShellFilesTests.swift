import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// A server with no SFTP, reached through its shell over a real SSH exec channel.
@Suite("Files through a server's shell, live", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveShellFilesTests {
    private func connect(_ server: SSHDFixture) async throws -> SSHConnection {
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }
        )
        try await connection.connect(openShell: false)
        return connection
    }

    @Test("A server without the sftp subsystem refuses SFTP, and its shell lists, copies and reports errors")
    func shellFallback() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false, sftp: false))
        defer { server.stop() }
        let connection = try await connect(server)
        defer { Task { await connection.disconnect() } }

        await #expect(throws: (any Error).self) { _ = try await connection.openSFTP(timeout: .seconds(5)) }

        let executor = connection.executor
        let hello = try await executor.run("echo cerberus-shell-ok")
        #expect(String(decoding: hello.output, as: UTF8.self).contains("cerberus-shell-ok"))
        // The exit status and standard error come back.
        let failed = try await executor.run("echo oops >&2; exit 3", allowing: [3])
        #expect(failed.status == 3)
        await #expect(throws: RemoteCommandFailed.self) { _ = try await executor.run("ls /definitely/not/here") }
        // Input reaches the command, end of file included.
        let echoed = try await executor.run("cat", input: Array("through the pipe".utf8))
        #expect(String(decoding: echoed.output, as: UTF8.self) == "through the pipe")

        let shell = ShellFileBackend(executor: executor, displayName: "live")
        let local = LocalFileBackend()
        let root = NSTemporaryDirectory() + "cerberus-shell-live-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root + "/src/folder", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/up", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/down", withIntermediateDirectories: true)
        let big = (0..<(32 * 1024 * 12 + 5)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 5) }
        try Data(big).write(to: URL(fileURLWithPath: root + "/src/folder/big.bin"))
        try Data("hi".utf8).write(to: URL(fileURLWithPath: root + "/src/folder/with space.txt"))

        let folder = try #require(try await local.stat(root + "/src/folder"))
        let up = try await TransferEngine.run(
            TransferRequest(source: local, sources: [folder], destination: shell, destinationDirectory: root + "/up"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(up.failures.isEmpty && up.filesCopied == 2)
        #expect(FileManager.default.contents(atPath: root + "/up/folder/big.bin").map(Array.init) == big)

        let listed = try await shell.list(root + "/up/folder").map(\.name).sorted()
        #expect(listed == ["big.bin", "with space.txt"])

        let remote = try #require(try await shell.stat(root + "/up/folder"))
        let down = try await TransferEngine.run(
            TransferRequest(source: shell, sources: [remote], destination: local, destinationDirectory: root + "/down"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(down.failures.isEmpty && down.filesCopied == 2)
        #expect(FileManager.default.contents(atPath: root + "/down/folder/big.bin").map(Array.init) == big)
        try? FileManager.default.removeItem(atPath: root)
    }
}
