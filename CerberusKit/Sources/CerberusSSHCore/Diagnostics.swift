import Foundation
import CerberusModels

/// One line of connection diagnostics, in the spirit of `ssh -v/-vv/-vvv`.
public struct DiagnosticEntry: Sendable, Equatable {
    /// Seconds since the connection object was created.
    public var elapsed: Double
    /// 1 (`-v`), 2 (`-vv`) or 3 (`-vvv`).
    public var level: Int
    public var message: String

    public init(elapsed: Double, level: Int, message: String) {
        self.elapsed = elapsed
        self.level = level
        self.message = message
    }

    /// Exactly the form OpenSSH prints: `debug1: Connection established.`
    public var terminalLine: String { "debug\(level): \(message)" }

    /// Timestamped form for the log viewer and saved logs.
    public var logLine: String {
        "[" + String(format: "%7.3f", elapsed) + "] " + terminalLine
    }
}

/// Collects diagnostics for one connection, filtered by verbosity.
///
/// Verbosity 0 records nothing, and message closures are not even evaluated, so the
/// default path costs a comparison. Messages must never contain secrets: log
/// algorithms, fingerprints and sizes, not passwords, passphrases, key material or
/// environment values.
final class DiagnosticSink: @unchecked Sendable {
    let verbosity: Int
    /// Names the connection in the app log (the host), so lines from several sessions can be told apart.
    let logLabel: String
    private let start: ContinuousClock.Instant
    private let prefix: String
    private let emit: @Sendable (DiagnosticEntry) -> Void

    init(verbosity: Int, label: String = "", emit: @escaping @Sendable (DiagnosticEntry) -> Void) {
        self.logLabel = label
        self.verbosity = max(0, min(3, verbosity))
        self.start = ContinuousClock.now
        self.prefix = ""
        self.emit = emit
    }

    private init(base: DiagnosticSink, prefix: String) {
        self.logLabel = base.logLabel
        self.verbosity = base.verbosity
        self.start = base.start
        self.prefix = prefix
        self.emit = base.emit
    }

    /// A sink that shares this one's clock and output but labels every line, used to
    /// tell the hops of a jump chain apart ("hop 1/2: …").
    func scoped(_ label: String) -> DiagnosticSink {
        DiagnosticSink(base: self, prefix: label)
    }

    var isEnabled: Bool { verbosity > 0 }

    func log(_ level: Int, _ message: @autoclosure () -> String) {
        guard level <= verbosity else { return }
        let parts = (ContinuousClock.now - start).components
        let elapsed = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        let line = LogRedactor.redact(prefix + message())
        emit(DiagnosticEntry(elapsed: elapsed, level: level, message: line))
        // The same narration goes to the app log (Xcode's console), at the connection log's level.
        CerberusLog.info("connection", "\(logLabel.isEmpty ? "" : "[\(logLabel)] ")\(line)")
    }
}


/// Receives a session's traffic for recording. Called from NIO event loops and
/// actors, so implementations must be thread-safe and quick.
public protocol TerminalRecorder: Sendable {
    /// Bytes from the server, escape sequences included.
    func recordOutput(_ bytes: [UInt8])
    /// Bytes sent to the server: typed input, pasted text and snippets.
    func recordInput(_ bytes: [UInt8])
    func recordResize(columns: Int, rows: Int)
    /// The session ended; flush and close.
    func recordFinished()
}
