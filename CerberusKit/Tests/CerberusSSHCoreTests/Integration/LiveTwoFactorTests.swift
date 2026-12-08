import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// Keyboard-interactive (TOTP) authentication against a real OpenSSH + PAM server.
@Suite("Two-factor sign-in", .serialized, .enabled(if: TOTPServerFixture.isAvailable))
struct LiveTwoFactorTests {
    private func credentials(_ pem: String) throws -> SSHCredentials {
        .privateKey(try OpenSSHKeyParser.parse(pem: pem))
    }

    private func target(port: Int, host: String = "127.0.0.1") -> ConnectionTarget {
        ConnectionTarget(
            hostname: host, port: port, username: "tester",
            connectTimeout: .seconds(8), handshakeTimeout: .seconds(30)
        )
    }

    private func read(_ connection: SSHConnection, until marker: String) async -> String {
        var text = ""
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let slice = connection.output.drain()
            if !slice.isEmpty { text += String(decoding: slice, as: UTF8.self) }
            if text.contains(marker) { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return text
    }

    // MARK: Direct sign-in

    @Test("A key plus a correct one-time code signs in")
    func keyAndCode() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }
        let asked = PromptCapture()

        let connection = SSHConnection(
            target: target(port: server.jumpboxPort),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { prompt in
                asked.record(prompt)
                return [TOTPServerFixture.code()]
            }
        )
        try await connection.connect()
        #expect(await connection.state.value == .active)

        try await connection.send(Array("echo twofactor-$((20+22))\n".utf8))
        #expect(await read(connection, until: "twofactor-42").contains("twofactor-42"))

        let prompt = try #require(asked.prompts.first)
        #expect(asked.prompts.count == 1)
        #expect(prompt.items.first?.text.contains("Verification code") == true, "\(prompt)")
        #expect(prompt.items.first?.echo == false, "a code must not be echoed")
        #expect(prompt.hostDescription == "tester@127.0.0.1")
        await connection.disconnect()
    }

    @Test("A wrong code is rejected, retried, and then authentication stops")
    func wrongCode() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }
        let attempts = PromptCapture()

        let connection = SSHConnection(
            target: target(port: server.jumpboxPort),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { prompt in attempts.record(prompt); return ["000000"] }
        )

        await #expect(throws: SSHError.self) { try await connection.connect() }
        let state = await connection.state.value
        guard case .disconnected(.authenticationFailed) = state else {
            Issue.record("expected an authentication failure, got \(state)"); return
        }
        #expect(!state.permitsAutoReconnect, "a rejected code must never be retried automatically")
        #expect(attempts.prompts.count >= 1 && attempts.prompts.count <= CredentialAuthDelegate.maximumKeyboardInteractiveAttempts)
    }

    @Test("Cancelling the code prompt ends sign-in cleanly")
    func cancelled() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }

        let connection = SSHConnection(
            target: target(port: server.jumpboxPort),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { _ in nil }
        )

        await #expect(throws: SSHError.authenticationCancelled) { try await connection.connect() }
        let state = await connection.state.value
        guard case .disconnected(.authenticationFailed(let detail)) = state else {
            Issue.record("expected an authentication failure, got \(state)"); return
        }
        #expect(detail.contains("cancelled"))
    }

    @Test("A server that needs a code fails clearly when the app has no way to ask")
    func noResponder() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }

        let connection = SSHConnection(
            target: target(port: server.jumpboxPort),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true }
        )
        await #expect(throws: SSHError.allAuthenticationMethodsExhausted) { try await connection.connect() }
    }

    @Test("A key alone is not enough on a server that also wants a code")
    func keyAloneRejected() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }
        let connection = SSHConnection(
            target: target(port: server.jumpboxPort),
            credentials: try credentials(server.unauthorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { _ in [TOTPServerFixture.code()] }
        )
        await #expect(throws: SSHError.self) { try await connection.connect() }
        let state = await connection.state.value
        guard case .disconnected(.authenticationFailed) = state else { Issue.record("got \(state)"); return }
    }

    @Test("The handshake watchdog is paused while the user types the code")
    func watchdogPausedWhileAsking() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }

        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.jumpboxPort, username: "tester",
                                     connectTimeout: .seconds(8), handshakeTimeout: .seconds(2)),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { _ in
                // Longer than the 2 s handshake allowance.
                try? await Task.sleep(for: .seconds(3))
                return [TOTPServerFixture.code()]
            }
        )
        try await connection.connect()
        #expect(await connection.state.value == .active)
        await connection.disconnect()
    }

    // MARK: Behind a jumpbox that needs a code (the reported scenario)

    @Test("A target behind a jumpbox that needs a code is reachable")
    func throughTwoFactorJumpbox() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }
        let asked = PromptCapture()
        let key = try credentials(server.authorizedKeyPEM)

        let connection = SSHConnection(
            // The target sits behind the jumpbox: only reachable as 127.0.0.1:2222 from inside it.
            target: ConnectionTarget(hostname: "127.0.0.1", port: 2222, username: "tester",
                                     connectTimeout: .seconds(8), handshakeTimeout: .seconds(30)),
            credentials: key,
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { prompt in asked.record(prompt); return [TOTPServerFixture.code()] },
            jumpHops: [JumpHop(target: target(port: server.jumpboxPort, host: "localhost"), credentials: key)]
        )

        try await connection.connect()
        #expect(await connection.state.value == .active)

        try await connection.send(Array("echo behind-jumpbox-$((1+1))\n".utf8))
        #expect(await read(connection, until: "behind-jumpbox-2").contains("behind-jumpbox-2"))

        // Only the jumpbox asked for a code, and the prompt says which host is asking.
        #expect(asked.prompts.count == 1)
        #expect(asked.prompts.first?.hostDescription == "tester@localhost")
        await connection.disconnect()
    }

    @Test("A wrong code on the jumpbox stops the chain before the target is contacted")
    func jumpboxRejectsCode() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }
        let key = try credentials(server.authorizedKeyPEM)

        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: 2222, username: "tester",
                                     connectTimeout: .seconds(8), handshakeTimeout: .seconds(30)),
            credentials: key,
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { _ in ["111111"] },
            jumpHops: [JumpHop(target: target(port: server.jumpboxPort, host: "localhost"), credentials: key)]
        )

        await #expect(throws: SSHError.self) { try await connection.connect() }
        let state = await connection.state.value
        guard case .disconnected(.authenticationFailed) = state else { Issue.record("got \(state)"); return }
    }

    // MARK: Code only

    @Test("A server that asks only for a code, with no key, accepts the code")
    func codeOnly() async throws {
        let server = try #require(await TOTPServerFixture.start(totpOnly: true))
        defer { server.stop() }

        let connection = SSHConnection(
            target: target(port: server.jumpboxPort),
            // Credentials exist but are not what this server wants; it only asks for the code.
            credentials: .password("not-what-it-wants"),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { _ in [TOTPServerFixture.code()] }
        )
        try await connection.connect()
        #expect(await connection.state.value == .active)
        await connection.disconnect()
    }

    // MARK: The log

    @Test("The log shows the question but never the code")
    func logHasNoCode() async throws {
        let server = try #require(await TOTPServerFixture.start())
        defer { server.stop() }
        let code = TOTPServerFixture.code()

        let connection = SSHConnection(
            target: target(port: server.jumpboxPort),
            credentials: try credentials(server.authorizedKeyPEM),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            keyboardInteractive: { _ in [code] },
            verbosity: 3
        )
        let events = connection.events
        try await connection.connect()
        await connection.disconnect()

        var log = ""
        for await event in events { if case .diagnostic(let entry) = event { log += entry.logLine + "\n" } }
        #expect(log.contains("keyboard-interactive"), "\(log)")
        #expect(log.contains("Verification code"), "the question is fine to log")
        #expect(!log.contains(code), "the answer must never appear in the log")
    }
}
