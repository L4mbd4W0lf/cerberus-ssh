import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// The `ssh -v`-style log, checked against a real OpenSSH server.
@Suite("Connection diagnostics", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveDiagnosticsTests {
    private func connection(
        _ server: SSHDFixture,
        verbosity: Int,
        key: String? = nil,
        approver: HostKeyApprover? = { _ in true }
    ) throws -> SSHConnection {
        SSHConnection(
            target: ConnectionTarget(
                hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                environment: ["TOPSECRETVALUE": "do-not-log-this"],
                connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)
            ),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: key ?? server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: approver,
            verbosity: verbosity
        )
    }

    /// Runs a connect/disconnect cycle and returns every diagnostic emitted.
    private func record(_ connection: SSHConnection, connectShouldSucceed: Bool = true) async throws -> [DiagnosticEntry] {
        let events = connection.events
        if connectShouldSucceed {
            try await connection.connect()
            try await Task.sleep(for: .milliseconds(300))   // let the -vv probe finish
        } else {
            _ = try? await connection.connect()
            try await Task.sleep(for: .milliseconds(300))
        }
        await connection.disconnect()
        var entries: [DiagnosticEntry] = []
        for await event in events {
            if case .diagnostic(let entry) = event { entries.append(entry) }
        }
        return entries
    }

    private func text(_ entries: [DiagnosticEntry]) -> String { entries.map(\.logLine).joined(separator: "\n") }

    @Test("Off by default: no diagnostics are produced")
    func offByDefault() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        #expect(try await record(try connection(server, verbosity: 0)).isEmpty)
    }

    @Test("-v narrates the handshake in order")
    func levelOne() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let entries = try await record(try connection(server, verbosity: 1))
        let lines = entries.map(\.message)

        #expect(entries.allSatisfy { $0.level == 1 })
        func index(_ fragment: String) -> Int? { lines.firstIndex { $0.contains(fragment) } }
        let order = [
            "Connecting to 127.0.0.1 port", "Connection established to", "Server host key: ssh-ed25519 SHA256:",
            "asking the user whether to trust", "Host key trusted and stored",
            "Offering public key: ssh-ed25519 SHA256:", "Authentication succeeded", "requesting pty",
            "requesting shell", "Entering interactive session", "Connection closed",
        ].map { fragment in (fragment, index(fragment)) }
        for (fragment, found) in order { #expect(found != nil, "missing: \(fragment)\n\(text(entries))") }
        let positions = order.compactMap(\.1)
        #expect(positions == positions.sorted(), "lines out of order:\n\(text(entries))")
    }

    @Test("-vv reports the library's initial method list without claiming it came from the server")
    func initialMethodsAreNotAttributedToServer() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let log = text(try await record(try connection(server, verbosity: 2)))
        #expect(log.contains("Starting authentication; methods we may try:"), "\(log)")
        #expect(!log.contains("Authentications that can continue: publickey,password,hostbased"), "\(log)")
    }

    @Test("-vv adds detail and reads the server's algorithm list")
    func levelTwo() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let entries = try await record(try connection(server, verbosity: 2))
        let log = text(entries)

        #expect(entries.contains { $0.level == 2 })
        #expect(!entries.contains { $0.level == 3 })
        #expect(log.contains("Remote identification: SSH-2.0-OpenSSH"), "\(log)")
        #expect(log.contains("peer server KEXINIT kex:"), "\(log)")
        #expect(log.contains("usable ciphers:"), "\(log)")
        #expect(log.contains("sending environment variable TOPSECRETVALUE"), "\(log)")
    }

    @Test("-vvv adds low-level detail and timestamps")
    func levelThree() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let entries = try await record(try connection(server, verbosity: 3))
        let log = text(entries)

        #expect(entries.contains { $0.level == 3 })
        #expect(log.contains("state: connecting -> "), "\(log)")
        #expect(log.contains("socket options"), "\(log)")
        #expect(entries.allSatisfy { $0.elapsed >= 0 })
        #expect(entries.first?.logLine.hasPrefix("[") == true)
    }

    @Test("Secrets never appear in the log, at any level")
    func noSecrets() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let entries = try await record(try connection(server, verbosity: 3))
        let log = text(entries)

        #expect(!log.contains("BEGIN OPENSSH"))
        #expect(!log.contains("do-not-log-this"), "environment values must not be logged")
        // Nothing resembling raw key material: the private PEM's body must not appear.
        let body = server.authorizedKeyPEM.split(separator: "\n").dropFirst().dropLast().joined()
        #expect(!log.contains(String(body.prefix(40))))
    }

    @Test("A failed login says which methods the server allowed and that none were left")
    func authFailureIsExplained() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let entries = try await record(
            try connection(server, verbosity: 1, key: server.unauthorizedKeyPEM), connectShouldSucceed: false
        )
        let log = text(entries)

        #expect(log.contains("Authentications that can continue: publickey"), "\(log)")
        #expect(log.contains("No more authentication methods to try"), "\(log)")
        #expect(log.contains("Connection failed:"), "\(log)")
    }

    @Test("A declined host key is logged as such")
    func declinedKeyIsLogged() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let entries = try await record(
            try connection(server, verbosity: 1, approver: { _ in false }), connectShouldSucceed: false
        )
        #expect(text(entries).contains("Host key was not trusted"))
    }

    @Test("Diagnostics are replayed to a subscriber that attaches late")
    func replayedToLateSubscribers() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server, verbosity: 1)
        try await connection.connect()
        let late = connection.events
        await connection.disconnect()

        var count = 0
        for await event in late { if case .diagnostic = event { count += 1 } }
        #expect(count > 5)
    }

    @Test("Entry formatting matches OpenSSH's debug line style")
    func formatting() {
        let entry = DiagnosticEntry(elapsed: 1.5, level: 2, message: "hello")
        #expect(entry.terminalLine == "debug2: hello")
        #expect(entry.logLine == "[  1.500] debug2: hello")
    }
}
