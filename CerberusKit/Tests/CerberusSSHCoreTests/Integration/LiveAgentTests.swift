import Testing
import Foundation
import CerberusVault
@testable import CerberusSSHCore

/// Signing in with keys held by a real `ssh-agent`, against a real OpenSSH server: the agent signs, the
/// app never sees the private key.
@Suite("ssh-agent sign-in, live", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveAgentTests {
    /// A real agent on a socket of its own, with `keys` added.
    final class RealAgent: @unchecked Sendable {
        let socket: String
        private let process = Process()

        init(keys: [String]) throws {
            socket = "/tmp/cag-\(UUID().uuidString.prefix(8)).sock"
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
            process.arguments = ["-D", "-a", socket]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: socket), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            for key in keys {
                let add = Process()
                add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
                add.arguments = [key]
                add.environment = ["SSH_AUTH_SOCK": socket]
                add.standardOutput = FileHandle.nullDevice
                add.standardError = FileHandle.nullDevice
                try add.run(); add.waitUntilExit()
            }
        }

        func stop() { process.terminate(); unlink(socket) }
    }

    private func connection(_ server: SSHDFixture, _ source: AgentSource, user: String = NSUserName()) -> SSHConnection {
        SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: user, connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .agent(source),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }
        )
    }

    private func keyFile(_ server: SSHDFixture, _ name: String) -> String { server.directory.appendingPathComponent(name).path }

    @Test("Signs in with the agent's ed25519 key")
    func ed25519() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let agent = try RealAgent(keys: [keyFile(server, "user")])
        defer { agent.stop() }

        let keys = try SSHAgentClient(socketPath: agent.socket).identities()
        #expect(keys.count == 1 && keys[0].algorithm == "ssh-ed25519")

        let session = connection(server, AgentSource(socketPath: agent.socket))
        try await session.connect()
        await session.disconnect()
    }

    @Test("Signs in with an RSA key held by the agent (the agent is asked for an rsa-sha2-512 signature)")
    func rsa() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let rsaPath = keyFile(server, "agent-rsa")
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", rsaPath]
        try keygen.run(); keygen.waitUntilExit()
        try server.authorize(publicKeyLine: String(contentsOfFile: rsaPath + ".pub", encoding: .utf8))

        let agent = try RealAgent(keys: [rsaPath])
        defer { agent.stop() }
        let keys = try SSHAgentClient(socketPath: agent.socket).identities()
        #expect(keys.first?.algorithm == "ssh-rsa")
        let session = connection(server, AgentSource(socketPath: agent.socket))
        try await session.connect()
        await session.disconnect()
    }

    @Test("Tries the agent's keys in turn until the server takes one, or only the one asked for")
    func severalKeys() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        // The key the server does not accept comes first in the agent.
        let agent = try RealAgent(keys: [keyFile(server, "other"), keyFile(server, "user")])
        defer { agent.stop() }
        let keys = try SSHAgentClient(socketPath: agent.socket).identities()
        #expect(keys.count == 2)

        let any = connection(server, AgentSource(socketPath: agent.socket))
        try await any.connect()
        await any.disconnect()

        // Pinned to a key the server accepts.
        let accepted = try #require(keys.first { key in
            (try? String(contentsOfFile: keyFile(server, "user.pub"), encoding: .utf8))?.contains(Data(key.blob).base64EncodedString()) == true
        })
        let pinned = connection(server, AgentSource(socketPath: agent.socket, keyFingerprint: accepted.fingerprintSHA256))
        try await pinned.connect()
        await pinned.disconnect()

        // Pinned to the one it does not: refused.
        let other = try #require(keys.first { $0 != accepted })
        let refused = connection(server, AgentSource(socketPath: agent.socket, keyFingerprint: other.fingerprintSHA256))
        await #expect(throws: (any Error).self) { try await refused.connect() }
    }

    @Test("An agent with no keys, a missing agent and a fingerprint it lacks each say so")
    func explainedFailures() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }

        let empty = try RealAgent(keys: [])
        defer { empty.stop() }
        do {
            try await connection(server, AgentSource(socketPath: empty.socket)).connect()
            Issue.record("signed in with no keys")
        } catch { #expect(String(describing: error).contains("holds no keys"), "\(error)") }

        do {
            try await connection(server, AgentSource(socketPath: "/tmp/no-such-agent.sock")).connect()
            Issue.record("signed in with no agent")
        } catch { #expect(String(describing: error).contains("Could not reach the ssh-agent"), "\(error)") }

        let some = try RealAgent(keys: [keyFile(server, "user")])
        defer { some.stop() }
        do {
            try await connection(server, AgentSource(socketPath: some.socket, keyFingerprint: "SHA256:nothere")).connect()
            Issue.record("signed in with a key the agent lacks")
        } catch { #expect(String(describing: error).contains("has no key SHA256:nothere"), "\(error)") }
    }
}
