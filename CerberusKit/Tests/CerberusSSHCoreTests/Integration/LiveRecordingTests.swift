import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// The recorder hook, against a real server.
@Suite("Session recording", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveRecordingTests {
    final class Capture: TerminalRecorder, @unchecked Sendable {
        private let lock = NSLock()
        private var _output: [UInt8] = [], _input: [UInt8] = []
        private var _sizes: [TerminalSize] = []
        private var _finished = 0
        var output: String { lock.withLock { String(decoding: _output, as: UTF8.self) } }
        var input: String { lock.withLock { String(decoding: _input, as: UTF8.self) } }
        var sizes: [TerminalSize] { lock.withLock { _sizes } }
        var finishedCount: Int { lock.withLock { _finished } }
        func recordOutput(_ bytes: [UInt8]) { lock.withLock { _output += bytes } }
        func recordInput(_ bytes: [UInt8]) { lock.withLock { _input += bytes } }
        func recordResize(columns: Int, rows: Int) { lock.withLock { _sizes.append(TerminalSize(columns: columns, rows: rows)) } }
        func recordFinished() { lock.withLock { _finished += 1 } }
    }

    private func connection(_ server: SSHDFixture, recorder: Capture) throws -> SSHConnection {
        SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }, recorder: recorder
        )
    }

    @Test("Output, input, size and the end of the session are all recorded")
    func recordsEverything() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let capture = Capture()
        let connection = try connection(server, recorder: capture)

        try await connection.resize(to: TerminalSize(columns: 101, rows: 33))
        try await connection.connect()
        try await connection.send(Array("echo recorded-$((20+22))\n".utf8))

        // Nothing drains the buffer here: the recording must not depend on the UI reading it.
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline, !capture.output.contains("recorded-42") {
            try await Task.sleep(for: .milliseconds(20))
        }
        await connection.disconnect()

        #expect(capture.output.contains("recorded-42"))
        #expect(capture.input.contains("echo recorded-$((20+22))"))
        #expect(capture.sizes.first == TerminalSize(columns: 101, rows: 33), "the starting size is recorded")
        #expect(capture.finishedCount == 1)
    }

    @Test("A connection with no recorder behaves as before")
    func noRecorder() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName()),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }
        )
        try await connection.connect()
        #expect(await connection.state.value == .active)
        await connection.disconnect()
    }
}
