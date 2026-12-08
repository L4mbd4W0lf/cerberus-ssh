import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// Jump hosts and keepalive against a real OpenSSH server.
///
/// The fixture server plays every role: it is the jump host, and it is also the
/// final target, reached by tunnelling through itself under a different name
/// ("localhost" vs "127.0.0.1") so each hop has its own host-key entry.
@Suite("Jump hosts and keepalive", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveJumpAndKeepAliveTests {
    private func target(_ server: SSHDFixture, host: String, keepAlive: Int = 0) -> ConnectionTarget {
        ConnectionTarget(
            hostname: host, port: server.port, username: NSUserName(),
            keepAliveInterval: keepAlive, connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)
        )
    }

    private func credentials(_ pem: String) throws -> SSHCredentials {
        .privateKey(try OpenSSHKeyParser.parse(pem: pem))
    }

    private func chain(
        _ server: SSHDFixture,
        hops: [(host: String, key: String?)],
        finalHost: String = "localhost",
        keepAlive: Int = 0,
        verbosity: Int = 0,
        store: any HostKeyStore = InMemoryHostKeyStore(),
        approver: HostKeyApprover? = { _ in true }
    ) throws -> SSHConnection {
        SSHConnection(
            target: target(server, host: finalHost, keepAlive: keepAlive),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: store,
            hostKeyApprover: approver,
            jumpHops: try hops.map {
                JumpHop(target: target(server, host: $0.host), credentials: try credentials($0.key ?? server.authorizedKeyPEM))
            },
            verbosity: verbosity
        )
    }

    private func read(_ connection: SSHConnection, until marker: String, timeout: Duration = .seconds(10)) async -> String {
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

    // MARK: Jump hosts

    @Test("A session opened through a jump host works, and each hop is host-key checked")
    func oneHop() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let prompts = PromptLog()
        let connection = try chain(server, hops: [("127.0.0.1", nil)], approver: { prompt in
            prompts.add(prompt.hostPattern); return true
        })

        try await connection.connect()
        #expect(await connection.state.value == .active)

        try await connection.send(Array("echo via-jump-$((20+22))\n".utf8))
        #expect(await read(connection, until: "via-jump-42").contains("via-jump-42"))

        // Both the jump host and the target were shown to the user, by their own names.
        #expect(prompts.patterns == ["127.0.0.1:\(server.port)", "localhost:\(server.port)"])
        await connection.disconnect()
    }

    @Test("The log labels each hop")
    func hopsAreLabelled() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try chain(server, hops: [("127.0.0.1", nil)], verbosity: 1)
        let events = connection.events
        try await connection.connect()
        await connection.disconnect()

        var log = ""
        for await event in events { if case .diagnostic(let entry) = event { log += entry.message + "\n" } }
        #expect(log.contains("hop 1/2: Connecting to jump host 127.0.0.1"), "\(log)")
        #expect(log.contains("hop 2/2: Connecting to target localhost"), "\(log)")
        #expect(log.contains("hop 1/2: Authentication succeeded"), "\(log)")
        #expect(log.contains("hop 2/2: Authentication succeeded"), "\(log)")
    }

    @Test("A rejected jump host key stops the chain before the target is contacted")
    func declinedJumpHostKey() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let prompts = PromptLog()
        let connection = try chain(server, hops: [("127.0.0.1", nil)], approver: { prompt in
            prompts.add(prompt.hostPattern); return false
        })

        await #expect(throws: SSHError.self) { try await connection.connect() }
        #expect(await connection.state.value == .disconnected(reason: .hostKeyRejected))
        #expect(prompts.patterns == ["127.0.0.1:\(server.port)"], "the target must never be asked about")
    }

    @Test("A jump host that rejects the credentials is reported as an authentication failure")
    func jumpHostAuthFailure() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try chain(server, hops: [("127.0.0.1", server.unauthorizedKeyPEM)])

        await #expect(throws: SSHError.allAuthenticationMethodsExhausted) { try await connection.connect() }
        let state = await connection.state.value
        guard case .disconnected(.authenticationFailed) = state else {
            Issue.record("expected an authentication failure, got \(state)"); return
        }
    }

    @Test("A target the jump host cannot reach is explained")
    func unreachableTarget() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        // Nothing listens on this port, so the jump host's forward attempt is refused.
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: 1, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(10)),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            jumpHops: [JumpHop(target: target(server, host: "127.0.0.1"), credentials: try credentials(server.authorizedKeyPEM))]
        )

        await #expect(throws: SSHError.self) { try await connection.connect() }
        let state = await connection.state.value
        guard case .disconnected(.transportError(let detail)) = state else {
            Issue.record("expected a transport error, got \(state)"); return
        }
        #expect(detail.contains("could not open a connection to 127.0.0.1 port 1"), "\(detail)")
    }

    // MARK: Keepalive

    @Test("A healthy connection keeps answering keepalives")
    func keepAliveHealthy() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = SSHConnection(
            target: target(server, host: "127.0.0.1", keepAlive: 1),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }, verbosity: 3
        )
        let events = connection.events
        try await connection.connect()
        try await Task.sleep(for: .seconds(2.6))

        #expect(await connection.state.value == .active, "a healthy connection must not be dropped")
        await connection.disconnect()
        var replies = 0
        for await event in events {
            if case .diagnostic(let entry) = event, entry.message == "keepalive: reply received" { replies += 1 }
        }
        #expect(replies >= 2, "saw \(replies) keepalive replies")
    }

    @Test("A server that stops answering is declared lost after three missed keepalives")
    func keepAliveDetectsDeadServer() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = SSHConnection(
            target: target(server, host: "127.0.0.1", keepAlive: 1),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }
        )
        try await connection.connect()

        server.freezeSessions()
        defer { server.thawSessions() }

        let deadline = ContinuousClock.now + .seconds(15)
        var state = await connection.state.value
        while ContinuousClock.now < deadline, !state.isDisconnected {
            try await Task.sleep(for: .milliseconds(200))
            state = await connection.state.value
        }
        #expect(state == .disconnected(reason: .keepAliveFailed), "got \(state)")
        #expect(state.permitsAutoReconnect, "a lost connection is worth reconnecting")
    }

    @Test("Keepalive off means no probing")
    func keepAliveOff() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = SSHConnection(
            target: target(server, host: "127.0.0.1", keepAlive: 0),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }, verbosity: 3
        )
        let events = connection.events
        try await connection.connect()
        try await Task.sleep(for: .milliseconds(1500))
        await connection.disconnect()
        var probes = 0
        for await event in events {
            if case .diagnostic(let entry) = event, entry.message.hasPrefix("keepalive") { probes += 1 }
        }
        #expect(probes == 0)
    }
}

final class PromptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ pattern: String) { lock.withLock { values.append(pattern) } }
    var patterns: [String] { lock.withLock { values } }
}
