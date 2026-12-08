import Testing
import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSH
import CerberusVault
@testable import CerberusSSHCore

@Suite("Credential offer ordering")
struct CredentialAuthDelegateTests {
    private func key() throws -> ParsedPrivateKey {
        try OpenSSHKeyParser.parse(pem: TestKeys.ed25519A)
    }

    /// Asks the delegate for its next offer, synchronously.
    private func nextOffer(
        _ delegate: CredentialAuthDelegate,
        available: NIOSSHAvailableUserAuthenticationMethods
    ) throws -> NIOSSHUserAuthenticationOffer? {
        let loop = EmbeddedEventLoop()
        defer { try? loop.syncShutdownGracefully() }
        let promise = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        delegate.nextAuthenticationType(availableMethods: available, nextChallengePromise: promise)
        return try promise.futureResult.wait()
    }

    @Test("A key is offered before a password")
    func keyBeforePassword() throws {
        let delegate = CredentialAuthDelegate(
            username: "ops",
            credentials: SSHCredentials(privateKey: try key(), password: "p@ss")
        )

        let first = try nextOffer(delegate, available: [.publicKey, .password])
        guard case .privateKey = first?.offer else {
            Issue.record("expected a public key offer first, got \(String(describing: first?.offer))")
            return
        }

        let second = try nextOffer(delegate, available: [.publicKey, .password])
        guard case .password = second?.offer else {
            Issue.record("expected a password offer second")
            return
        }
    }

    @Test("Each credential is offered at most once")
    func noRepeatedOffers() throws {
        let delegate = CredentialAuthDelegate(
            username: "ops",
            credentials: .password("p@ss")
        )

        _ = try nextOffer(delegate, available: [.password])

        #expect(throws: SSHError.allAuthenticationMethodsExhausted) {
            _ = try nextOffer(delegate, available: [.password])
        }
    }

    @Test("Methods the server will not accept are skipped")
    func respectsServerMethods() throws {
        let delegate = CredentialAuthDelegate(
            username: "ops",
            credentials: SSHCredentials(privateKey: try key(), password: "p@ss")
        )

        // The server only allows passwords, so the key must not be offered.
        let offer = try nextOffer(delegate, available: [.password])
        guard case .password = offer?.offer else {
            Issue.record("expected a password offer")
            return
        }
    }

    @Test("An empty password is not offered")
    func emptyPasswordIsNotAnOffer() throws {
        let delegate = CredentialAuthDelegate(username: "ops", credentials: .password(""))

        #expect(throws: SSHError.allAuthenticationMethodsExhausted) {
            _ = try nextOffer(delegate, available: [.password])
        }
    }

    @Test("Running out of credentials fails the handshake rather than hanging")
    func exhaustionFailsPromise() throws {
        let delegate = CredentialAuthDelegate(
            username: "ops",
            credentials: .privateKey(try key())
        )

        _ = try nextOffer(delegate, available: [.publicKey])

        #expect(throws: SSHError.allAuthenticationMethodsExhausted) {
            _ = try nextOffer(delegate, available: [.publicKey, .password])
        }
    }

    @Test("The username is carried on every offer")
    func usernameIsPropagated() throws {
        let delegate = CredentialAuthDelegate(username: "deploy", credentials: .password("p@ss"))
        let offer = try nextOffer(delegate, available: [.password])
        #expect(offer?.username == "deploy")
    }

    @Test("Attempts are reported for the connection log")
    func reportsAttempts() throws {
        let recorder = AttemptRecorder()
        let delegate = CredentialAuthDelegate(
            username: "ops",
            credentials: SSHCredentials(privateKey: try key(), password: "p@ss"),
            onAttempt: { recorder.record($0) }
        )

        _ = try nextOffer(delegate, available: [.publicKey, .password])
        _ = try nextOffer(delegate, available: [.publicKey, .password])

        #expect(recorder.attempts == ["publickey (ssh-ed25519)", "password"])
    }
}

@Suite("Connection preconditions")
struct SSHConnectionTests {
    @Test("Connecting with no credentials fails before touching the network")
    func rejectsEmptyCredentials() async {
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "198.51.100.1", username: "ops"),
            credentials: SSHCredentials(),
            hostKeyStore: InMemoryHostKeyStore()
        )

        await #expect(throws: SSHError.noCredentials) {
            try await connection.connect()
        }
    }

    @Test("Sending before connecting is refused")
    func sendRequiresConnection() async {
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "198.51.100.1", username: "ops"),
            credentials: .password("p@ss"),
            hostKeyStore: InMemoryHostKeyStore()
        )

        await #expect(throws: SSHError.notConnected) {
            try await connection.send(Array("ls\n".utf8))
        }
    }

    @Test("A host-key mismatch maps to a non-recoverable disconnect")
    func mismatchIsNotRetried() {
        let error = SSHError.hostKeyMismatch(
            pattern: "example.com:22",
            expected: "SHA256:a",
            actual: "SHA256:b"
        )
        let reason = SSHConnection.disconnectReason(for: error)

        #expect(reason == .hostKeyMismatch(pattern: "example.com:22", expected: "SHA256:a", actual: "SHA256:b"))
        #expect(!reason.isRecoverable)
    }

    @Test("Exhausted credentials map to an authentication failure, not a retry")
    func authFailureIsNotRetried() {
        let reason = SSHConnection.disconnectReason(for: SSHError.allAuthenticationMethodsExhausted)

        #expect(!reason.isRecoverable)
        if case .authenticationFailed = reason {} else {
            Issue.record("expected an authentication failure, got \(reason)")
        }
    }

    @Test("Unexpected transport errors stay recoverable so reconnect can run")
    func transportErrorsAreRecoverable() {
        struct Boom: Error {}
        #expect(SSHConnection.disconnectReason(for: Boom()).isRecoverable)
    }

    @Test("A target derives its trust-store key from host and port")
    func hostKeyPattern() {
        let target = ConnectionTarget(hostname: "example.com", port: 2222, username: "ops")
        #expect(target.hostKeyPattern == "example.com:2222")
    }

    @Test("A target with no explicit name displays its hostname")
    func displayFallsBackToHostname() {
        #expect(ConnectionTarget(hostname: "example.com", username: "ops").displayName == "example.com")
    }
}

final class AttemptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    var attempts: [String] { lock.withLock { values } }

    func record(_ attempt: String) {
        lock.withLock { values.append(attempt) }
    }
}
