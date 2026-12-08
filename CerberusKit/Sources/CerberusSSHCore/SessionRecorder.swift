import Foundation
import CryptoKit
import CerberusModels
import CerberusVault

/// Records one connection to an encrypted recording: the server's output always, and what
/// the user types only if the host opted in, and then never while a password, passphrase or
/// verification code is being asked for.
public final class SessionRecorder: TerminalRecorder, @unchecked Sendable {
    public let writer: RecordingWriter
    public let recordsInput: Bool

    private let lock = NSLock()
    private var redactor = InputRedactor()

    public init(url: URL, key: SymmetricKey, meta: RecordingMeta) throws {
        writer = try RecordingWriter(url: url, key: key, meta: meta)
        recordsInput = meta.recordsInput
    }

    public func recordOutput(_ bytes: [UInt8]) {
        writer.output(bytes)
        // Only needed to know when a secret is being asked for.
        if recordsInput { lock.withLock { redactor.observeOutput(bytes) } }
    }

    public func recordInput(_ bytes: [UInt8]) {
        guard recordsInput else { return }
        let (recordable, withheld) = lock.withLock { redactor.filterInput(bytes) }
        if withheld > 0 { writer.redacted(byteCount: withheld) }
        if !recordable.isEmpty { writer.input(recordable) }
    }

    public func recordResize(columns: Int, rows: Int) { writer.resize(columns: columns, rows: rows) }

    public func recordFinished() { writer.close() }
}
