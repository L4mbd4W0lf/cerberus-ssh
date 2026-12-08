import Testing
import Foundation
import NIOSSH
import CerberusModels
import CerberusVault
@testable import CerberusSSHCore

/// Drives `SSHConnection` against a real OpenSSH server (see ``SSHDFixture``).
@Suite("Live SSH session", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveSessionTests {
    // MARK: Helpers

    private func target(_ server: SSHDFixture, handshake: Duration = .seconds(20)) -> ConnectionTarget {
        ConnectionTarget(
            hostname: "127.0.0.1",
            port: server.port,
            username: NSUserName(),
            connectTimeout: .seconds(5),
            handshakeTimeout: handshake
        )
    }

    private func credentials(_ pem: String) throws -> SSHCredentials {
        .privateKey(try OpenSSHKeyParser.parse(pem: pem))
    }

    private func connection(
        _ server: SSHDFixture,
        key: String? = nil,
        store: any HostKeyStore = InMemoryHostKeyStore(),
        approver: HostKeyApprover? = { _ in true },
        handshake: Duration = .seconds(20)
    ) throws -> SSHConnection {
        SSHConnection(
            target: target(server, handshake: handshake),
            credentials: try credentials(key ?? server.authorizedKeyPEM),
            hostKeyStore: store,
            hostKeyApprover: approver
        )
    }

    /// Drains output until `marker` appears or the deadline passes.
    private func read(
        _ connection: SSHConnection,
        until marker: String,
        timeout: Duration = .seconds(10)
    ) async -> String {
        var text = ""
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let slice = connection.output.drain()
            if !slice.isEmpty { text += String(decoding: slice, as: UTF8.self) }
            if text.contains(marker) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return text
    }

    private func waitForState(
        _ connection: SSHConnection,
        timeout: Duration = .seconds(10),
        where predicate: (ConnectionState) -> Bool
    ) async -> ConnectionState {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let state = await connection.state.value
            if predicate(state) { return state }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await connection.state.value
    }

    private func command(_ text: String, on connection: SSHConnection) async throws {
        try await connection.send(Array((text + "\n").utf8))
    }

    // MARK: Happy path

    @Test("Connects with a key, trusts the host on first use, and runs a command")
    func connectAndRun() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let store = InMemoryHostKeyStore()
        let prompts = PromptRecorder()

        let connection = try connection(server, store: store, approver: { prompt in
            prompts.record(prompt)
            return true
        })
        try await connection.connect()
        #expect(await connection.state.value == .active)

        try await command("echo hello-$((40+2))", on: connection)
        #expect(await read(connection, until: "hello-42").contains("hello-42"))

        // The first-seen key was shown to the user, then recorded.
        #expect(prompts.prompt?.fingerprintSHA256 == SSHFingerprint.sha256(of: try #require(server.hostKey)))
        let stored = try await store.keys(forPattern: "127.0.0.1:\(server.port)")
        #expect(stored.count == 1)

        await connection.disconnect()
    }

    @Test("The lifecycle passes through every state in order")
    func lifecycleOrder() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)
        let events = connection.events

        try await connection.connect()
        await connection.disconnect()

        var states: [ConnectionState] = []
        for await event in events {
            if case .stateChanged(let state) = event { states.append(state) }
        }
        #expect(states == [
            .connecting, .verifyingHostKey, .authenticating, .authenticated,
            .channelOpen, .active, .disconnected(reason: .userInitiated),
        ])
    }

    // MARK: Failure classification (F5)

    @Test("An unauthorised key is reported as an authentication failure")
    func authFailure() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server, key: server.unauthorizedKeyPEM)

        await #expect(throws: SSHError.allAuthenticationMethodsExhausted) {
            try await connection.connect()
        }
        let state = await connection.state.value
        guard case .disconnected(let reason) = state else {
            Issue.record("expected disconnected, got \(state)"); return
        }
        if case .authenticationFailed = reason {} else { Issue.record("wrong reason: \(reason)") }
        #expect(!reason.isRecoverable, "auth failures must never auto-reconnect")
    }

    @Test("Declining the host key refuses the connection")
    func declinedHostKey() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let store = InMemoryHostKeyStore()
        let connection = try connection(server, store: store, approver: { _ in false })

        await #expect(throws: SSHError.self) { try await connection.connect() }

        #expect(await connection.state.value == .disconnected(reason: .hostKeyRejected))
        #expect(try await store.keys(forPattern: "127.0.0.1:\(server.port)").isEmpty)
    }

    @Test("A changed host key is a fatal mismatch, never retried")
    func hostKeyMismatch() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let other = try SSHDFixtureKeys.unrelatedHostKey
        let store = InMemoryHostKeyStore(seed: [
            StoredHostKey(hostPattern: "127.0.0.1:\(server.port)", key: other)
        ])
        let connection = try connection(server, store: store)

        await #expect(throws: SSHError.self) { try await connection.connect() }

        let state = await connection.state.value
        guard case .disconnected(let reason) = state, case .hostKeyMismatch = reason else {
            Issue.record("expected a host key mismatch, got \(state)"); return
        }
        #expect(!reason.isRecoverable)
    }

    // MARK: Incompatible servers

    /// A server NIOSSH cannot negotiate with must fail with an explanation, before any
    /// trust prompt, rather than a bare `NIOSSHError.keyExchangeNegotiationFailure`.
    private func expectIncompatible(_ connection: SSHConnection, mentioning words: [String]) async {
        await #expect(throws: SSHError.self) { try await connection.connect() }
        let state = await connection.state.value
        guard case .disconnected(.incompatibleServer(let detail)) = state else {
            Issue.record("expected an incompatible-server reason, got \(state)"); return
        }
        for word in words { #expect(detail.contains(word), "missing '\(word)' in: \(detail)") }
        #expect(!detail.contains("NIOSSHError"))
        #expect(!DisconnectReason.incompatibleServer(detail).isRecoverable)
    }

    @Test("A server whose only host key is RSA can be reached, and the trust prompt shows it")
    func rsaOnlyServer() async throws {
        let server = try #require(await SSHDFixture.start(hostKeyType: "rsa"))
        defer { server.stop() }
        let prompts = PromptRecorder()
        let connection = try connection(server, approver: { prompt in prompts.record(prompt); return true })

        try await connection.connect()
        await connection.disconnect()
        #expect(prompts.prompt?.keyType == "ssh-rsa")
    }

    @Test("A handshake that stalls is bounded by the watchdog")
    func handshakeTimeout() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        // Hold the host-key prompt open longer than the timeout *would* allow if the
        // watchdog were running: it must be paused while the user decides.
        let connection = try connection(server, approver: { _ in
            try? await Task.sleep(for: .seconds(2))
            return true
        }, handshake: .seconds(1))

        try await connection.connect()
        #expect(await connection.state.value == .active)
        await connection.disconnect()
    }

    // MARK: Terminal behaviour (F4)

    @Test("The PTY starts at the size the view reported before the session was live")
    func initialSizeIsHonoured() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)

        try await connection.resize(to: TerminalSize(columns: 101, rows: 33))
        try await connection.connect()

        try await command("stty size; echo SIZE-$((2+2))", on: connection)
        let text = await read(connection, until: "SIZE-4")
        #expect(text.contains("33 101"), "got: \(text)")
        await connection.disconnect()
    }

    @Test("A resize after connecting reaches the remote PTY")
    func resizeIsAnnounced() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)
        try await connection.connect()

        try await connection.resize(to: TerminalSize(columns: 120, rows: 40))
        try await Task.sleep(for: .milliseconds(200))
        try await command("stty size; echo RESIZE-$((2+2))", on: connection)
        let text = await read(connection, until: "RESIZE-4")
        #expect(text.contains("40 120"), "got: \(text)")
        await connection.disconnect()
    }

    // MARK: Throughput (F6)

    @Test("A multi-megabyte flood arrives complete, with the buffer staying bounded")
    func floodIsLosslessAndBounded() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)
        try await connection.connect()

        let total = 6_000_000
        try await command(
            "head -c \(total) /dev/zero | tr '\\000' 'Q'; echo END-$((1+1))", on: connection
        )

        var received = 0
        var tail = ""
        var peak = 0
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline, !tail.contains("END-2") {
            peak = max(peak, connection.output.count)
            let slice = connection.output.drain(limit: 32 * 1024)
            if slice.isEmpty {
                try? await Task.sleep(for: .milliseconds(5))
                continue
            }
            received += slice.reduce(0) { $0 + ($1 == UInt8(ascii: "Q") ? 1 : 0) }
            tail = String((tail + String(decoding: slice.suffix(64), as: UTF8.self)).suffix(128))
            // A deliberately slow consumer, so back-pressure has to engage.
            try? await Task.sleep(for: .microseconds(300))
        }

        // The shell echoes the typed command line, which contains a stray 'Q' or two.
        #expect(received >= total, "lost \(total - received) bytes")
        #expect(received <= total + 8, "duplicated bytes: \(received - total)")
        // High watermark plus one SSH window of slack in flight.
        #expect(peak <= connection.output.highWatermark + 4 * 1024 * 1024, "buffer grew to \(peak)")
        await connection.disconnect()
    }

    // MARK: Lifecycle (F7)

    @Test("A finished connection cannot be reused")
    func singleUse() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)
        try await connection.connect()
        await connection.disconnect()

        await #expect(throws: SSHError.connectionConsumed) { try await connection.connect() }
    }

    @Test("A fresh connection can follow a finished one")
    func reconnectWithNewConnection() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let store = InMemoryHostKeyStore()

        let first = try connection(server, store: store)
        try await first.connect()
        await first.disconnect()

        let second = try connection(server, store: store)
        try await second.connect()
        try await command("echo again-$((1+1))", on: second)
        #expect(await read(second, until: "again-2").contains("again-2"))
        await second.disconnect()
    }

    @Test("The remote closing the shell is reported as a remote close")
    func remoteExit() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)
        try await connection.connect()

        try await command("exit", on: connection)
        let state = await waitForState(connection) {
            if case .disconnected = $0 { true } else { false }
        }
        #expect(state == .disconnected(reason: .remoteClosed))
        #expect(state.permitsAutoReconnect)
    }
}

/// A valid Ed25519 key that is not the fixture server's.
enum SSHDFixtureKeys {
    static var unrelatedHostKey: NIOSSHPublicKey {
        get throws { try Fixtures.publicKey(Fixtures.serverKeyA) }
    }
}
