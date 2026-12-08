import Testing
import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSH
import CerberusModels
import CerberusVault
@testable import CerberusSSHCore

@Suite("Host key trust on first use")
struct TOFUHostKeyVerifierTests {
    /// Drives the verifier and returns the promise outcome plus the decision it reported.
    private func validate(
        key: NIOSSHPublicKey,
        store: any HostKeyStore,
        pattern: String = "example.com:22",
        approver: HostKeyApprover? = { _ in true }
    ) async -> (Result<Void, any Error>, TOFUHostKeyVerifier.HostKeyDecision?) {
        let recorder = DecisionRecorder()
        let verifier = TOFUHostKeyVerifier(
            hostPattern: pattern,
            store: store,
            approver: approver,
            onDecision: { recorder.record($0) }
        )
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let promise = group.next().makePromise(of: Void.self)
        verifier.validateHostKey(hostKey: key, validationCompletePromise: promise)

        let outcome: Result<Void, any Error>
        do {
            try await promise.futureResult.get()
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        try? await group.shutdownGracefully()
        return (outcome, recorder.decision)
    }

    @Test("An unknown host is trusted and its key recorded")
    func firstUseIsTrusted() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore()

        let (result, decision) = await validate(key: key, store: store)

        #expect(throws: Never.self) { try result.get() }
        #expect(decision == .trustedOnFirstUse(fingerprint: SSHFingerprint.sha256(of: key)))

        let recorded = try await store.keys(forPattern: "example.com:22")
        #expect(recorded.count == 1)
        #expect(recorded.first?.source == .tofu)
        #expect(recorded.first?.fingerprintSHA256 == SSHFingerprint.sha256(of: key))
    }

    @Test("The user is shown the key's fingerprint and art before trusting it")
    func promptCarriesFingerprint() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let seen = PromptRecorder()

        _ = await validate(key: key, store: InMemoryHostKeyStore(), approver: { prompt in
            seen.record(prompt)
            return true
        })

        let prompt = try #require(seen.prompt)
        #expect(prompt.hostPattern == "example.com:22")
        #expect(prompt.keyType == "ssh-ed25519")
        #expect(prompt.fingerprintSHA256 == SSHFingerprint.sha256(of: key))
        #expect(prompt.randomArt.split(separator: "\n").count == 11)
    }

    @Test("Declining the prompt refuses the connection and stores nothing")
    func declinedKeyIsNotStored() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore()

        let (result, decision) = await validate(key: key, store: store, approver: { _ in false })

        #expect(throws: SSHError.hostKeyDeclined(pattern: "example.com:22")) { try result.get() }
        #expect(decision == .declinedByUser(fingerprint: SSHFingerprint.sha256(of: key)))
        #expect(try await store.keys(forPattern: "example.com:22").isEmpty)
    }

    @Test("With no approver, an unknown host is refused rather than trusted")
    func noApproverMeansNoTrust() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore()

        let (result, _) = await validate(key: key, store: store, approver: nil)

        #expect(throws: SSHError.hostKeyDeclined(pattern: "example.com:22")) { try result.get() }
        #expect(try await store.keys(forPattern: "example.com:22").isEmpty)
    }

    @Test("A known host never prompts")
    func knownHostDoesNotPrompt() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [StoredHostKey(hostPattern: "example.com:22", key: key)])
        let seen = PromptRecorder()

        _ = await validate(key: key, store: store, approver: { prompt in
            seen.record(prompt)
            return true
        })

        #expect(seen.prompt == nil)
    }

    @Test("Replacing a pinned key is only possible by removing it explicitly")
    func removeThenTrustAgain() async throws {
        let (pinned, replacement) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [StoredHostKey(hostPattern: "example.com:22", key: pinned)])

        try await store.removeKeys(forPattern: "example.com:22")
        let (result, decision) = await validate(key: replacement, store: store)

        #expect(throws: Never.self) { try result.get() }
        #expect(decision == .trustedOnFirstUse(fingerprint: SSHFingerprint.sha256(of: replacement)))
    }

    @Test("When every stored key is revoked, a different key is a fresh first use")
    func onlyRevokedKeysAllowNewTrust() async throws {
        let (old, fresh) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [
            StoredHostKey(
                hostPattern: "example.com:22",
                keyType: SSHFingerprint.keyType(of: old),
                wireBlob: SSHFingerprint.wireBlob(of: old),
                fingerprintSHA256: SSHFingerprint.sha256(of: old),
                revoked: true
            )
        ])

        let (result, decision) = await validate(key: fresh, store: store)

        #expect(throws: Never.self) { try result.get() }
        #expect(decision == .trustedOnFirstUse(fingerprint: SSHFingerprint.sha256(of: fresh)))
    }

    @Test("A matching pinned key is accepted without storing a duplicate")
    func pinnedKeyMatches() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [
            StoredHostKey(hostPattern: "example.com:22", key: key)
        ])

        let (result, decision) = await validate(key: key, store: store)

        #expect(throws: Never.self) { try result.get() }
        #expect(decision == .matchedPinnedKey(fingerprint: SSHFingerprint.sha256(of: key)))
        #expect(try await store.keys(forPattern: "example.com:22").count == 1)
    }

    @Test("A changed host key is refused outright")
    func mismatchIsRefused() async throws {
        let (pinned, impostor) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [
            StoredHostKey(hostPattern: "example.com:22", key: pinned)
        ])

        let (result, decision) = await validate(key: impostor, store: store)

        #expect(throws: SSHError.self) { try result.get() }
        #expect(
            decision == .rejectedMismatch(
                expected: SSHFingerprint.sha256(of: pinned),
                actual: SSHFingerprint.sha256(of: impostor)
            )
        )
        // The impostor's key must never be written to the trust store.
        let recorded = try await store.keys(forPattern: "example.com:22")
        #expect(recorded.count == 1)
        #expect(recorded.first?.fingerprintSHA256 == SSHFingerprint.sha256(of: pinned))
    }

    @Test("There is no way to accept a mismatched key")
    func mismatchHasNoOverride() async throws {
        let (pinned, impostor) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [
            StoredHostKey(hostPattern: "example.com:22", key: pinned)
        ])

        // Repeating the attempt must not wear the policy down.
        for _ in 0..<3 {
            let (result, _) = await validate(key: impostor, store: store)
            #expect(throws: SSHError.self) { try result.get() }
        }
        #expect(try await store.keys(forPattern: "example.com:22").count == 1)
    }

    @Test("A revoked key is refused even though it matches")
    func revokedKeyRefused() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [
            StoredHostKey(
                hostPattern: "example.com:22",
                keyType: SSHFingerprint.keyType(of: key),
                wireBlob: SSHFingerprint.wireBlob(of: key),
                fingerprintSHA256: SSHFingerprint.sha256(of: key),
                source: .imported,
                revoked: true
            )
        ])

        let (result, decision) = await validate(key: key, store: store)

        #expect(throws: SSHError.hostKeyRevoked(pattern: "example.com:22")) { try result.get() }
        #expect(decision == .rejectedRevoked(fingerprint: SSHFingerprint.sha256(of: key)))
    }

    @Test("Trust is scoped to host and port")
    func trustIsPortScoped() async throws {
        let (key, _) = try Fixtures.distinctKeyPair()
        let store = InMemoryHostKeyStore(seed: [
            StoredHostKey(hostPattern: "example.com:22", key: key)
        ])

        // A different port is a different entry, so this is a first use, not a match.
        let (result, decision) = await validate(key: key, store: store, pattern: "example.com:2222")

        #expect(throws: Never.self) { try result.get() }
        #expect(decision == .trustedOnFirstUse(fingerprint: SSHFingerprint.sha256(of: key)))
    }
}

/// Captures the single decision the verifier reports.
final class DecisionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TOFUHostKeyVerifier.HostKeyDecision?

    var decision: TOFUHostKeyVerifier.HostKeyDecision? { lock.withLock { value } }

    func record(_ decision: TOFUHostKeyVerifier.HostKeyDecision) {
        lock.withLock { value = decision }
    }
}

final class PromptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HostKeyPrompt?
    var prompt: HostKeyPrompt? { lock.withLock { value } }
    func record(_ prompt: HostKeyPrompt) { lock.withLock { value = prompt } }
}
