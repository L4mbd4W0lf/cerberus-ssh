import Foundation
import CerberusModels
import CerberusVault

/// An immutable, `Sendable` snapshot of everything needed to dial one hop.
///
/// SwiftData models are main-actor bound and are not safe to hand to the SSH
/// engine, so the UI layer flattens a ``SSHHost`` into this before connecting.
public struct ConnectionTarget: Sendable, Equatable {
    public var hostID: UUID
    public var displayName: String
    public var hostname: String
    public var port: Int
    public var username: String
    public var terminalType: String
    public var environment: [String: String]
    public var initialCommand: String?
    public var keepAliveInterval: Int
    public var connectTimeout: Duration
    /// Bound on key exchange plus authentication. Paused while a host-key prompt is up.
    public var handshakeTimeout: Duration

    public init(
        hostID: UUID = UUID(),
        displayName: String = "",
        hostname: String,
        port: Int = 22,
        username: String,
        terminalType: String = "xterm-256color",
        environment: [String: String] = [:],
        initialCommand: String? = nil,
        keepAliveInterval: Int = 60,
        connectTimeout: Duration = .seconds(15),
        handshakeTimeout: Duration = .seconds(30)
    ) {
        self.hostID = hostID
        self.displayName = displayName.isEmpty ? hostname : displayName
        self.hostname = hostname
        self.port = port
        self.username = username
        self.terminalType = terminalType
        self.environment = environment
        self.initialCommand = initialCommand
        self.keepAliveInterval = keepAliveInterval
        self.connectTimeout = connectTimeout
        self.handshakeTimeout = handshakeTimeout
    }

    /// Key used for host-key lookups.
    public var hostKeyPattern: String { "\(hostname):\(port)" }

    @MainActor
    public init(host: SSHHost, username: String? = nil) {
        self.init(
            hostID: host.id,
            displayName: host.displayLabel,
            hostname: host.hostname,
            port: host.port,
            username: username ?? host.loginUsername ?? NSUserName(),
            terminalType: host.terminalType,
            environment: host.environment,
            initialCommand: host.initialCommand,
            keepAliveInterval: host.keepAliveInterval
        )
    }
}

/// One intermediate host in a ProxyJump chain: where to dial and what to
/// authenticate with. Each hop has its own identity and its own host-key check.
public struct JumpHop: Sendable {
    public var target: ConnectionTarget
    public var credentials: SSHCredentials

    public init(target: ConnectionTarget, credentials: SSHCredentials) {
        self.target = target
        self.credentials = credentials
    }
}

/// Credential material resolved from the vault, ready to offer to a server.
///
/// Offers are attempted in the order the server permits them: a key first, then a
/// password.
/// Where to sign in with a key an ssh-agent holds, instead of one this app keeps.
public struct AgentSource: Sendable, Equatable {
    public var socketPath: String
    /// Use only the agent's key with this fingerprint (`SHA256:…`); nil offers each key the agent has.
    public var keyFingerprint: String?

    public init(socketPath: String, keyFingerprint: String? = nil) {
        self.socketPath = socketPath
        self.keyFingerprint = keyFingerprint
    }
}

public struct SSHCredentials: @unchecked Sendable {
    public var privateKey: ParsedPrivateKey?
    public var password: String?
    public var agent: AgentSource?
    /// A server that asks for nothing: the SSH "none" method is offered, once, and no secret is sent.
    public var allowsNoAuthentication: Bool

    public init(
        privateKey: ParsedPrivateKey? = nil, password: String? = nil, agent: AgentSource? = nil,
        allowsNoAuthentication: Bool = false
    ) {
        self.privateKey = privateKey
        self.password = password
        self.agent = agent
        self.allowsNoAuthentication = allowsNoAuthentication
    }

    public static var noAuthentication: SSHCredentials { SSHCredentials(allowsNoAuthentication: true) }

    public static func agent(_ source: AgentSource) -> SSHCredentials {
        SSHCredentials(agent: source)
    }

    public static func password(_ value: String) -> SSHCredentials {
        SSHCredentials(password: value)
    }

    public static func privateKey(_ key: ParsedPrivateKey) -> SSHCredentials {
        SSHCredentials(privateKey: key)
    }

    public var isEmpty: Bool { privateKey == nil && agent == nil && (password?.isEmpty ?? true) && !allowsNoAuthentication }
}

/// Errors surfaced by the SSH engine.
public enum SSHError: Error, Equatable, CustomStringConvertible {
    case alreadyConnected
    /// A connection is single-use; reconnecting needs a fresh ``SSHConnection``.
    case connectionConsumed
    case notConnected
    case noCredentials
    case allAuthenticationMethodsExhausted
    /// The user dismissed a one-time-code (keyboard-interactive) question.
    case authenticationCancelled
    case hostKeyMismatch(pattern: String, expected: String, actual: String)
    case hostKeyRevoked(pattern: String)
    case hostKeyDeclined(pattern: String)
    case channelRejected(String)
    case timedOut
    /// The server and this app share no host-key, key-exchange or cipher algorithm.
    case incompatibleServer(String)
    case underlying(String)

    public var description: String {
        switch self {
        case .alreadyConnected:
            "This session is already connected."
        case .connectionConsumed:
            "This connection has ended. Start a new one to reconnect."
        case .notConnected:
            "The session is not connected."
        case .noCredentials:
            "No credentials are configured for this host."
        case .allAuthenticationMethodsExhausted:
            "The server rejected every credential this identity can offer."
        case .authenticationCancelled:
            "Sign-in was cancelled."
        case .hostKeyMismatch(let pattern, let expected, let actual):
            """
            Host key for \(pattern) does not match the key recorded on first use.
            Expected \(expected) but the server presented \(actual). \
            The connection was refused.
            """
        case .hostKeyRevoked(let pattern):
            "The stored host key for \(pattern) is marked revoked."
        case .hostKeyDeclined(let pattern):
            "The host key for \(pattern) was not trusted."
        case .channelRejected(let detail):
            "The server refused to open a session channel: \(detail)."
        case .timedOut:
            "Timed out while connecting."
        case .incompatibleServer(let detail):
            detail
        case .underlying(let detail):
            detail
        }
    }
}
