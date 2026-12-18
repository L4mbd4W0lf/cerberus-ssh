import Foundation
import Darwin

/// Makes sure only one automatic backup is written at a time, by the app (on its schedule or Back Up Now) or by
/// the background agent, which is another process running the same program.
///
/// It is an `flock` on a file in Application Support: the system releases it when the holder closes it, exits or
/// crashes, so a run that dies never leaves the next one locked out. Taking it never waits: a run that finds it
/// held leaves the backup to the run already under way.
public struct BackupLock: Sendable {
    public let url: URL

    public init(url: URL = BackupLock.defaultURL) {
        self.url = url
    }

    public static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("CerberusSSH", isDirectory: true)
            .appendingPathComponent("backup.lock")
    }

    /// The lock, while it is held. Released by ``release()``, or when this goes away.
    public final class Held: @unchecked Sendable {
        // Only `release()` touches the descriptor, under the lock below, so this is safe to hand across.
        private var descriptor: Int32
        private let guardLock = NSLock()

        fileprivate init(descriptor: Int32) { self.descriptor = descriptor }

        public func release() {
            guardLock.lock()
            defer { guardLock.unlock() }
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }

        deinit { release() }
    }

    public enum LockError: Error, CustomStringConvertible {
        case cannotOpen(Int32)

        public var description: String {
            switch self {
            case .cannotOpen(let code): "The backup lock file could not be opened (\(String(cString: strerror(code))))."
            }
        }
    }

    /// Takes the lock, or returns nil at once if another run holds it.
    public func acquire() throws -> Held? {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw LockError.cannotOpen(errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { return nil }
            throw LockError.cannotOpen(code)
        }
        return Held(descriptor: descriptor)
    }
}
