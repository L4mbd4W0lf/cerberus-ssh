import Foundation
import NIOCore
import NIOSSH
import CerberusModels
import CerberusVault

/// A host key as persisted in the app-private trust store.
public struct StoredHostKey: Sendable, Equatable {
    public var hostPattern: String
    public var keyType: String
    public var wireBlob: Data
    public var fingerprintSHA256: String
    public var source: HostKeySource
    public var revoked: Bool

    public init(
        hostPattern: String,
        keyType: String,
        wireBlob: Data,
        fingerprintSHA256: String,
        source: HostKeySource = .tofu,
        revoked: Bool = false
    ) {
        self.hostPattern = hostPattern
        self.keyType = keyType
        self.wireBlob = wireBlob
        self.fingerprintSHA256 = fingerprintSHA256
        self.source = source
        self.revoked = revoked
    }

    public init(hostPattern: String, key: NIOSSHPublicKey, source: HostKeySource = .tofu) {
        self.init(
            hostPattern: hostPattern,
            keyType: SSHFingerprint.keyType(of: key),
            wireBlob: SSHFingerprint.wireBlob(of: key),
            fingerprintSHA256: SSHFingerprint.sha256(of: key),
            source: source
        )
    }
}

/// Persistence boundary for the trust store.
///
/// Implemented against SwiftData in the app and in memory in tests, so the TOFU
/// policy can be verified without a database.
public protocol HostKeyStore: Sendable {
    /// Every key recorded for `pattern`, revoked ones included.
    func keys(forPattern pattern: String) async throws -> [StoredHostKey]
    func store(_ key: StoredHostKey) async throws
    /// Forgets every key for `pattern`. Used only by the explicit "Replace stored
    /// key" action, never by the connection path.
    func removeKeys(forPattern pattern: String) async throws
}

/// What the user is shown when a host presents a key we have never seen.
public struct HostKeyPrompt: Sendable, Equatable {
    public var hostPattern: String
    public var keyType: String
    public var fingerprintSHA256: String
    public var randomArt: String

    public init(hostPattern: String, keyType: String, fingerprintSHA256: String, randomArt: String) {
        self.hostPattern = hostPattern
        self.keyType = keyType
        self.fingerprintSHA256 = fingerprintSHA256
        self.randomArt = randomArt
    }
}

/// Asks the user whether to trust a first-seen host key. The connection is
/// suspended until this returns.
public typealias HostKeyApprover = @Sendable (HostKeyPrompt) async -> Bool

/// Trust-store implementation backed by a dictionary. Used by tests and previews.
public actor InMemoryHostKeyStore: HostKeyStore {
    private var storage: [String: [StoredHostKey]] = [:]

    public init(seed: [StoredHostKey] = []) {
        for key in seed {
            storage[key.hostPattern, default: []].append(key)
        }
    }

    public func keys(forPattern pattern: String) async throws -> [StoredHostKey] {
        storage[pattern] ?? []
    }

    public func store(_ key: StoredHostKey) async throws {
        storage[key.hostPattern, default: []].append(key)
    }

    public func removeKeys(forPattern pattern: String) async throws {
        storage[pattern] = nil
    }
}

/// Trust-on-first-use host key verification.
///
/// The first time a host is seen, the user is shown its fingerprint and must
/// approve it; only then is it recorded. On every later connection the key must
/// match byte for byte. A mismatch is a hard failure: there is deliberately no
/// "connect anyway" path, because the one time that prompt matters is the one time
/// the user will click through it. Replacing a pinned key is a separate, explicit
/// action in the UI.
///
/// With no `approver` a first-seen key is refused: trust is never granted by default.
public final class TOFUHostKeyVerifier: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let hostPattern: String
    private let store: any HostKeyStore
    private let approver: HostKeyApprover?
    private let onDecision: @Sendable (HostKeyDecision) -> Void
    private let onFailure: @Sendable (any Error) -> Void
    private let diagnostics: DiagnosticSink?

    public enum HostKeyDecision: Sendable, Equatable {
        case trustedOnFirstUse(fingerprint: String)
        case matchedPinnedKey(fingerprint: String)
        case declinedByUser(fingerprint: String)
        case rejectedMismatch(expected: String, actual: String)
        case rejectedRevoked(fingerprint: String)
    }

    public convenience init(
        hostPattern: String,
        store: any HostKeyStore,
        approver: HostKeyApprover? = nil,
        onDecision: @escaping @Sendable (HostKeyDecision) -> Void = { _ in },
        onFailure: @escaping @Sendable (any Error) -> Void = { _ in }
    ) {
        self.init(
            hostPattern: hostPattern, store: store, approver: approver,
            onDecision: onDecision, onFailure: onFailure, diagnostics: nil
        )
    }

    init(
        hostPattern: String,
        store: any HostKeyStore,
        approver: HostKeyApprover?,
        onDecision: @escaping @Sendable (HostKeyDecision) -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void,
        diagnostics: DiagnosticSink?
    ) {
        self.diagnostics = diagnostics
        self.hostPattern = hostPattern
        self.store = store
        self.approver = approver
        self.onDecision = onDecision
        self.onFailure = onFailure
    }

    public func validateHostKey(
        hostKey: NIOSSHPublicKey,
        validationCompletePromise: EventLoopPromise<Void>
    ) {
        let pattern = hostPattern
        let store = store
        let approver = approver
        let onDecision = onDecision
        let onFailure = onFailure
        let presented = StoredHostKey(hostPattern: pattern, key: hostKey)
        let diagnostics = diagnostics
        diagnostics?.log(1, "Server host key: \(presented.keyType) \(presented.fingerprintSHA256)")

        func reject(_ error: SSHError) {
            onFailure(error)
            validationCompletePromise.fail(error)
        }

        Task {
            do {
                let known = try await store.keys(forPattern: pattern)
                let active = known.filter { !$0.revoked }
                diagnostics?.log(2, "Trust store holds \(known.count) key(s) for \(pattern) (\(active.count) active)")

                if let match = known.first(where: { $0.wireBlob == presented.wireBlob }) {
                    if match.revoked {
                        diagnostics?.log(1, "Host key \(match.fingerprintSHA256) is marked revoked; refusing")
                        onDecision(.rejectedRevoked(fingerprint: match.fingerprintSHA256))
                        reject(.hostKeyRevoked(pattern: pattern))
                    } else {
                        diagnostics?.log(1, "Host key matches the trusted key for \(pattern)")
                        onDecision(.matchedPinnedKey(fingerprint: match.fingerprintSHA256))
                        validationCompletePromise.succeed(())
                    }
                    return
                }

                if active.isEmpty {
                    // First use (or every earlier key was revoked): ask the user.
                    diagnostics?.log(1, "No trusted key for \(pattern); asking the user whether to trust it")
                    let prompt = HostKeyPrompt(
                        hostPattern: pattern,
                        keyType: presented.keyType,
                        fingerprintSHA256: presented.fingerprintSHA256,
                        randomArt: SSHFingerprint.randomArt(
                            ofPublicKeyBlob: presented.wireBlob,
                            keyType: presented.keyType
                        )
                    )
                    guard let approver, await approver(prompt) else {
                        diagnostics?.log(1, "Host key was not trusted; closing the connection")
                        onDecision(.declinedByUser(fingerprint: presented.fingerprintSHA256))
                        reject(.hostKeyDeclined(pattern: pattern))
                        return
                    }
                    try await store.store(presented)
                    diagnostics?.log(1, "Host key trusted and stored for \(pattern)")
                    onDecision(.trustedOnFirstUse(fingerprint: presented.fingerprintSHA256))
                    validationCompletePromise.succeed(())
                    return
                }

                // A key of a type we have never seen for this host is still a
                // mismatch: accepting it would let a server downgrade us onto an
                // attacker-controlled algorithm.
                let expected = active.map(\.fingerprintSHA256).joined(separator: ", ")
                diagnostics?.log(1, "WARNING: host key changed. Stored \(expected), server presented \(presented.fingerprintSHA256)")
                onDecision(
                    .rejectedMismatch(expected: expected, actual: presented.fingerprintSHA256)
                )
                reject(
                    .hostKeyMismatch(
                        pattern: pattern,
                        expected: expected,
                        actual: presented.fingerprintSHA256
                    )
                )
            } catch {
                onFailure(error)
                validationCompletePromise.fail(error)
            }
        }
    }
}
