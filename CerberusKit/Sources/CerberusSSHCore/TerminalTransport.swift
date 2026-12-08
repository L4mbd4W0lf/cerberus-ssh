import Foundation
import NIOCore
import NIOSSH

/// Terminal viewport geometry.
public struct TerminalSize: Sendable, Equatable {
    public var columns: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(columns: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.columns = max(1, columns)
        self.rows = max(1, rows)
        self.pixelWidth = max(0, pixelWidth)
        self.pixelHeight = max(0, pixelHeight)
    }

    public static let `default` = TerminalSize(columns: 80, rows: 24)
}

/// Everything a terminal view needs from whatever is feeding it.
///
/// The only conformer is ``SSHConnection``. This is load-bearing: by routing the
/// terminal through a protocol whose sole implementation is an SSH channel, there
/// is no code path by which a view could ever be attached to a local process.
public protocol TerminalTransport: Actor {
    /// Bytes arriving from the remote shell, plus lifecycle notifications.
    nonisolated var events: AsyncStream<TerminalEvent> { get }

    /// Remote output. Drain it when ``TerminalEvent/outputAvailable`` fires.
    nonisolated var output: OutputBuffer { get }

    /// Current lifecycle state.
    var state: ConnectionStateBox { get }

    /// Sends user keystrokes to the remote shell.
    func send(_ bytes: [UInt8]) async throws

    /// Informs the remote shell that the viewport changed.
    func resize(to size: TerminalSize) async throws

    /// Closes the session.
    func disconnect() async
}

/// Wrapper so ``ConnectionState`` can cross the actor boundary as a value.
public struct ConnectionStateBox: Sendable, Equatable {
    public var value: ConnectionState
    public init(_ value: ConnectionState) { self.value = value }
}

/// Events published by a ``TerminalTransport``.
public enum TerminalEvent: Sendable {
    case stateChanged(ConnectionState)
    /// ``OutputBuffer`` has bytes waiting (stdout and stderr merged). Transient:
    /// not replayed to late subscribers, because the bytes themselves are retained.
    case outputAvailable
    /// A pre-authentication banner sent by the server.
    case banner(String)
    /// Diagnostic breadcrumb, e.g. `publickey (ssh-ed25519)`.
    case authenticationAttempt(String)
    /// Outcome of host-key verification.
    case hostKeyDecision(TOFUHostKeyVerifier.HostKeyDecision)
    /// The remote command exited with this status.
    case exit(status: Int)
    case failed(message: String)
    /// A `debug1`…`debug3` line, emitted only when connection logging is on.
    case diagnostic(DiagnosticEntry)

    /// Lifecycle events are replayed to late subscribers; wake-ups are not.
    var isReplayable: Bool {
        if case .outputAvailable = self { return false }
        return true
    }
}

// Re-export so views only need to import CerberusSSHCore.
@_exported import protocol Foundation.LocalizedError
import CerberusModels
public typealias ConnectionState = CerberusModels.ConnectionState
public typealias DisconnectReason = CerberusModels.DisconnectReason
