import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// SFTP against a real OpenSSH server's `sftp-server`: the channel, the client, the backend and
/// the transfer engine end to end, in both directions.
@Suite("SFTP, live", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveSFTPTests {
    private func session(_ server: SSHDFixture) async throws -> (SSHConnection, SFTPClient) {
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }
        )
        try await connection.connect(openShell: false)
        return (connection, try await connection.openSFTP())
    }

    private func scratch() throws -> String {
        let path = NSTemporaryDirectory() + "cerberus-sftp-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test("Lists, stats and makes folders over the real channel")
    func basics() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        defer { Task { await client.close(); await connection.disconnect() } }

        let root = try scratch()
        try Data("hello".utf8).write(to: URL(fileURLWithPath: root + "/a.txt"))
        let home = try await client.realpath(".")
        #expect(home.hasPrefix("/"))
        let names = try await client.listDirectory(root).map(\.filename)
        #expect(names == ["a.txt"])
        #expect(try await client.stat(root + "/a.txt").size == 5)
        try await client.makeDirectory(root + "/sub")
        #expect(try await client.stat(root + "/sub").isDirectory)
        await #expect(throws: SFTPError.self) { _ = try await client.stat(root + "/missing") }
    }

    @Test("A file goes up and comes back down unchanged, across several windows of chunks")
    func roundTrip() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        defer { Task { await client.close(); await connection.disconnect() } }

        let local = LocalFileBackend()
        let remote = SFTPFileBackend(client: client, displayName: "test")
        let root = try scratch()
        let bytes = (0..<(32 * 1024 * 40 + 777)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) }
        try Data(bytes).write(to: URL(fileURLWithPath: root + "/big.bin"))
        try await local.makeDirectory(root + "/up")
        try await local.makeDirectory(root + "/down")

        let big = try #require(try await local.stat(root + "/big.bin"))
        _ = try await TransferEngine.run(
            TransferRequest(source: local, sources: [big], destination: remote, destinationDirectory: root + "/up"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(FileManager.default.contents(atPath: root + "/up/big.bin").map(Array.init) == bytes)

        let uploaded = try #require(try await remote.stat(root + "/up/big.bin"))
        _ = try await TransferEngine.run(
            TransferRequest(source: remote, sources: [uploaded], destination: local, destinationDirectory: root + "/down"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(FileManager.default.contents(atPath: root + "/down/big.bin").map(Array.init) == bytes)
    }

    @Test("A folder tree, permissions and a server-to-server style copy within one server")
    func tree() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        defer { Task { await client.close(); await connection.disconnect() } }

        let local = LocalFileBackend()
        let remote = SFTPFileBackend(client: client, displayName: "test")
        let root = try scratch()
        try FileManager.default.createDirectory(atPath: root + "/t/inner", withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: root + "/t/a"))
        try Data("yy".utf8).write(to: URL(fileURLWithPath: root + "/t/inner/b"))
        try await local.setPermissions(root + "/t/a", 0o750)
        try await local.makeDirectory(root + "/dest")

        let tree = try #require(try await local.stat(root + "/t"))
        let summary = try await TransferEngine.run(
            TransferRequest(source: local, sources: [tree], destination: remote, destinationDirectory: root + "/dest"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(summary.filesCopied == 2 && summary.failures.isEmpty)
        #expect(try await remote.stat(root + "/dest/t/a")?.mode == 0o750)

        // Remote to remote through this process.
        try await remote.makeDirectory(root + "/dest2")
        let copied = try #require(try await remote.stat(root + "/dest/t"))
        _ = try await TransferEngine.run(
            TransferRequest(source: remote, sources: [copied], destination: remote, destinationDirectory: root + "/dest2"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(FileManager.default.contents(atPath: root + "/dest2/t/inner/b") == Data("yy".utf8))

        try await FileOperations.removeTree(remote, try #require(try await remote.stat(root + "/dest2")))
        #expect(!FileManager.default.fileExists(atPath: root + "/dest2"))
    }

    @Test("Modification times survive an upload, and an interrupted upload resumes")
    func datesAndResume() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        defer { Task { await client.close(); await connection.disconnect() } }

        let local = LocalFileBackend()
        let remote = SFTPFileBackend(client: client, displayName: "test")
        let root = try scratch()
        let bytes = (0..<(32 * 1024 * 8)).map { UInt8(truncatingIfNeeded: $0 &* 3 &+ $0 >> 5) }
        try Data(bytes).write(to: URL(fileURLWithPath: root + "/f.bin"))
        try await local.setModified(root + "/f.bin", Date(timeIntervalSince1970: 1_100_000_000))
        try await local.makeDirectory(root + "/up")

        // The first 64 KiB are already on the server under the partial name (they must be the file's own: a resume
        // compares them with the source before carrying on).
        try Data(bytes.prefix(64 * 1024)).write(to: URL(fileURLWithPath: root + "/up/f.bin" + TransferEngine.partialSuffix))
        let entry = try #require(try await local.stat(root + "/f.bin"))
        let asked = Box()
        let summary = try await TransferEngine.run(
            TransferRequest(source: local, sources: [entry], destination: remote, destinationDirectory: root + "/up"),
            conflict: { c in asked.set(c.partialSize); return ConflictResolution(.resume) }, progress: { _ in })

        #expect(asked.value == 64 * 1024 && summary.resumeRestarted == 0)
        let result = try #require(FileManager.default.contents(atPath: root + "/up/f.bin")).map { $0 }
        #expect(result.count == bytes.count)
        #expect(result == bytes)
        #expect(try await remote.stat(root + "/up/f.bin")?.modified == Date(timeIntervalSince1970: 1_100_000_000))
    }

    @Test("Within one session the server copies a file itself, and across sessions it does not")
    func serverSideCopy() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        let (otherConnection, otherClient) = try await session(server)
        defer { Task { await client.close(); await connection.disconnect(); await otherClient.close(); await otherConnection.disconnect() } }

        // The server must announce the extension (OpenSSH 9.0 and later); otherwise there is nothing to test.
        guard await client.supportsCopyData else { return }

        let remote = SFTPFileBackend(client: client, displayName: "a")
        let sameSession = SFTPFileBackend(client: client, displayName: "a again")
        let other = SFTPFileBackend(client: otherClient, displayName: "b")
        #expect(await remote.canCopy(to: sameSession))
        #expect(await remote.canCopy(to: other) == false, "two sessions to one server cannot share open files")
        #expect(await remote.canCopy(to: LocalFileBackend()) == false)

        let root = try scratch()
        let bytes = (0..<(1024 * 1024 + 321)).map { UInt8(truncatingIfNeeded: $0 &* 11 &+ $0 >> 4) }
        try Data(bytes).write(to: URL(fileURLWithPath: root + "/f.bin"))
        try FileManager.default.createDirectory(atPath: root + "/to", withIntermediateDirectories: true)
        let entry = try #require(try await remote.stat(root + "/f.bin"))
        let last = LastProgress()
        let summary = try await TransferEngine.run(
            TransferRequest(source: remote, sources: [entry], destination: sameSession, destinationDirectory: root + "/to"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { last.set($0) })
        #expect(summary.filesCopied == 1 && summary.failures.isEmpty)
        #expect(FileManager.default.contents(atPath: root + "/to/f.bin").map(Array.init) == bytes)
        #expect(last.value.bytesDone == UInt64(bytes.count))

        // Across two sessions it falls back to streaming, and still works.
        try FileManager.default.createDirectory(atPath: root + "/to2", withIntermediateDirectories: true)
        _ = try await TransferEngine.run(
            TransferRequest(source: remote, sources: [entry], destination: other, destinationDirectory: root + "/to2"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(FileManager.default.contents(atPath: root + "/to2/f.bin").map(Array.init) == bytes)
    }

    @Test("Links go up and down as links, and a move on the server renames")
    func linksAndMoves() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        defer { Task { await client.close(); await connection.disconnect() } }

        let local = LocalFileBackend()
        let remote = SFTPFileBackend(client: client, displayName: "test")
        let root = try scratch()
        try Data("x".utf8).write(to: URL(fileURLWithPath: root + "/real"))
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: "real")
        try await local.makeDirectory(root + "/up"); try await local.makeDirectory(root + "/down"); try await local.makeDirectory(root + "/moved")

        // Up as a link (the server's SYMLINK has its arguments the other way round to the draft).
        let link = try #require(try await local.stat(root + "/link"))
        let up = try await TransferEngine.run(
            TransferRequest(source: local, sources: [link], destination: remote, destinationDirectory: root + "/up"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(up.linksCopied == 1 && up.failures.isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root + "/up/link") == "real")
        #expect(try await remote.readLink(root + "/up/link") == "real")
        #expect(try await remote.stat(root + "/up/link")?.isSymlink == true)

        // Down again.
        let uploaded = try #require(try await remote.stat(root + "/up/link"))
        _ = try await TransferEngine.run(
            TransferRequest(source: remote, sources: [uploaded], destination: local, destinationDirectory: root + "/down"),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root + "/down/link") == "real")

        // A move within the server is a rename; one from the Mac to the server copies and deletes.
        let real = try #require(try await remote.stat(root + "/up/link"))
        let renamed = try await TransferEngine.run(
            TransferRequest(source: remote, sources: [real], destination: remote, destinationDirectory: root + "/moved", removesSources: true),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(renamed.itemsRenamed == 1)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root + "/moved/link") == "real")
        let file = try #require(try await local.stat(root + "/real"))
        let moved = try await TransferEngine.run(
            TransferRequest(source: local, sources: [file], destination: remote, destinationDirectory: root + "/moved", removesSources: true),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(moved.filesCopied == 1 && moved.sourcesRemoved == 1)
        #expect(FileManager.default.contents(atPath: root + "/moved/real").map(Array.init) == Array("x".utf8))
        #expect(!FileManager.default.fileExists(atPath: root + "/real"))
    }

    @Test("Rename, a missing file and a refused write come back as errors, not hangs")
    func errors() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        defer { Task { await client.close(); await connection.disconnect() } }

        let root = try scratch()
        try Data("1".utf8).write(to: URL(fileURLWithPath: root + "/one"))
        try await client.rename(root + "/one", to: root + "/two")
        #expect(FileManager.default.fileExists(atPath: root + "/two"))
        await #expect(throws: SFTPError.status(.noSuchFile, "No such file")) { try await client.remove(root + "/one") }
        await #expect(throws: SFTPError.self) { _ = try await client.open("/nonexistent-dir/x", flags: [.write, .create]) }
    }

    @Test("When the connection ends, the client's requests fail rather than wait forever")
    func connectionEnds() async throws {
        let server = try #require(await SSHDFixture.start(forceShell: false))
        defer { server.stop() }
        let (connection, client) = try await session(server)
        await connection.disconnect()
        await #expect(throws: SFTPError.self) { _ = try await client.realpath(".") }
    }

    @Test("A server with a forced command has no SFTP, and says so")
    func noSubsystem() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }
        )
        try await connection.connect(openShell: false)
        defer { Task { await connection.disconnect() } }
        await #expect(throws: SFTPError.noAnswer) { _ = try await connection.openSFTP(timeout: .seconds(2)) }
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock(); private var stored: UInt64?
    func set(_ v: UInt64?) { lock.withLock { stored = v } }
    var value: UInt64? { lock.withLock { stored } }
}

private final class LastProgress: @unchecked Sendable {
    private let lock = NSLock(); private var latest = TransferProgress()
    func set(_ p: TransferProgress) { lock.withLock { latest = p } }
    var value: TransferProgress { lock.withLock { latest } }
}
