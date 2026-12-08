import Testing
import Foundation
import CryptoKit
import CerberusModels
import CerberusVault
@testable import CerberusSSHCore

/// A session recorded end to end: real server, real encryption, real redaction.
@Suite("Session recording storage end to end", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveRecordingStorageTests {
    private let key = SymmetricKey(size: .bits256)

    private func record(
        _ server: SSHDFixture, recordInput: Bool, _ script: (SSHConnection) async throws -> Void
    ) async throws -> RecordingContents {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cerberus-e2e-\(UUID().uuidString)/s.clog")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let recorder = try SessionRecorder(
            url: url, key: key,
            meta: RecordingMeta(hostName: "fixture", hostname: "127.0.0.1", username: NSUserName(), recordsInput: recordInput)
        )
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }, recorder: recorder
        )
        try await connection.connect()
        try await script(connection)
        await connection.disconnect()
        return try RecordingReader.read(url: url, key: key)
    }

    private func waitFor(_ text: String, in connection: SSHConnection) async {
        var seen = ""
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline, !seen.contains(text) {
            seen += String(decoding: connection.output.drain(), as: UTF8.self)
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func text(_ contents: RecordingContents, input: Bool) -> String {
        var bytes: [UInt8] = []
        for event in contents.events {
            switch (event, input) {
            case (.input(_, let chunk), true), (.output(_, let chunk), false): bytes += chunk
            default: break
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    @Test("A recorded session replays what the server printed, and is marked complete")
    func outputOnly() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let contents = try await record(server, recordInput: false) { connection in
            try await connection.send(Array("echo logged-$((20+22))\n".utf8))
            await waitFor("logged-42", in: connection)
        }
        #expect(contents.isComplete)
        #expect(text(contents, input: false).contains("logged-42"))
        #expect(text(contents, input: true).isEmpty, "input is not recorded unless the host opted in")
        #expect(ANSIText.plainText(of: contents.events).contains("logged-42"))
    }

    @Test("Typed input is recorded when opted in")
    func withInput() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let contents = try await record(server, recordInput: true) { connection in
            try await connection.send(Array("echo visible-$((1+1))\n".utf8))
            await waitFor("visible-2", in: connection)
        }
        #expect(text(contents, input: true).contains("echo visible-$((1+1))"))
        #expect(AsciicastExport.render(contents).contains("\"i\""))
    }

    @Test("A password typed at a prompt is withheld from the log, ordinary input around it is kept")
    func passwordIsRedacted() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let secret = "hunter2-SECRET"

        let contents = try await record(server, recordInput: true) { connection in
            // A real prompt on a real PTY: the server prints "Password: " and reads without echo.
            try await connection.send(Array("echo before-1; read -s -p 'Password: ' pw; echo; echo after-$((2+3))\n".utf8))
            await waitFor("Password:", in: connection)
            try await connection.send(Array((secret + "\n").utf8))
            await waitFor("after-5", in: connection)
            try await connection.send(Array("echo later-9\n".utf8))
            await waitFor("later-9", in: connection)
        }

        let typed = text(contents, input: true)
        #expect(typed.contains("before-1"), "input before the prompt is recorded")
        #expect(!typed.contains(secret), "the secret must never be written to the log")
        #expect(!typed.contains("hunter2"))
        #expect(typed.contains("later-9"), "input after the Return is recorded again")

        let redacted = contents.events.compactMap { event -> Int? in
            if case .inputRedacted(_, let count) = event { count } else { nil }
        }
        #expect(redacted.reduce(0, +) >= secret.utf8.count, "the log notes that something was withheld")
        #expect(!AsciicastExport.render(contents).contains(secret))
    }

    @Test("The file on disk contains neither the output nor the input in the clear")
    func ciphertextOnly() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cerberus-e2e-\(UUID().uuidString)/s.clog")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let recorder = try SessionRecorder(url: url, key: key, meta: RecordingMeta(hostName: "f", hostname: "h", username: "u", recordsInput: true))
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName()),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }, recorder: recorder
        )
        try await connection.connect()
        try await connection.send(Array("echo CLEARTEXT-MARKER-77\n".utf8))
        await waitFor("CLEARTEXT-MARKER-77", in: connection)
        await connection.disconnect()

        let raw = try Data(contentsOf: url)
        #expect(raw.range(of: Data("CLEARTEXT-MARKER-77".utf8)) == nil)
    }
}
