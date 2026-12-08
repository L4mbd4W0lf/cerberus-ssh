import Foundation

/// How an ``Identity`` proves who it is.
public enum IdentityKind: String, Codable, Sendable, CaseIterable {
    case password
    case privateKey
    case agent

    public var displayName: String {
        switch self {
        case .password: "Password"
        case .privateKey: "Private key"
        case .agent: "SSH agent"
        }
    }
}

/// Where a ``VaultKey`` came from.
public enum KeyOrigin: String, Codable, Sendable {
    case imported, generated

    public var displayName: String { self == .generated ? "Generated" : "Imported" }
}

/// The three port-forwarding shapes.
public enum ForwardKind: String, Codable, Sendable, CaseIterable {
    case local
    case remote
    case dynamic

    public var displayName: String {
        switch self {
        case .local: "Local"
        case .remote: "Remote"
        case .dynamic: "Dynamic (SOCKS5)"
        }
    }
}

/// Provenance of a stored host key.
public enum HostKeySource: String, Codable, Sendable {
    case tofu
    case imported
    case manual
}

/// Lifecycle of a single SSH connection.
public enum ConnectionState: Equatable, Sendable {
    case idle
    case resolving
    case connecting
    case verifyingHostKey
    case authenticating
    case authenticated
    case channelOpen
    case active
    case reconnecting(attempt: Int)
    case disconnected(reason: DisconnectReason)

    /// Whether a terminal attached to this state can accept input.
    public var isLive: Bool {
        switch self {
        case .active, .channelOpen: true
        default: false
        }
    }

    public var isDisconnected: Bool {
        if case .disconnected = self { true } else { false }
    }

    /// Whether auto-reconnect is permitted from here.
    public var permitsAutoReconnect: Bool {
        guard case .disconnected(let reason) = self else { return false }
        return reason.isRecoverable
    }
}

/// Why a connection ended. Drives whether reconnect is attempted.
public enum DisconnectReason: Equatable, Sendable {
    case userInitiated
    case remoteClosed
    case timedOut
    case keepAliveFailed
    case authenticationFailed(String)
    /// `pattern` is the address (host:port) whose key changed: in a chain, the hop that presented it, not the last host.
    case hostKeyMismatch(pattern: String, expected: String, actual: String)
    case hostKeyRejected
    /// No algorithm in common with the server; retrying cannot help.
    case incompatibleServer(String)
    case transportError(String)

    /// Auth failures and host-key problems must never be retried automatically.
    public var isRecoverable: Bool {
        switch self {
        case .remoteClosed, .timedOut, .keepAliveFailed, .transportError:
            true
        case .userInitiated, .authenticationFailed, .hostKeyMismatch, .hostKeyRejected, .incompatibleServer:
            false
        }
    }

    public var isFatal: Bool { !isRecoverable && self != .userInitiated }
}
