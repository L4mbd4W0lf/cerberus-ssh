import Foundation

/// Lossless, bounded hand-off of terminal bytes from the NIO event loop to the UI.
///
/// The SSH channel reads only while the buffer has room. Once it holds
/// ``highWatermark`` bytes the channel handler stops issuing reads, which withholds
/// the SSH window adjustment, so the server throttles instead of this side dropping
/// data. Draining below ``lowWatermark`` resumes reading. Bytes are therefore never
/// lost and memory stays bounded.
///
/// Single consumer: the terminal emulator drains it, and wakes on
/// ``TerminalEvent/outputAvailable``.
public final class OutputBuffer: @unchecked Sendable {
    public let highWatermark: Int
    public let lowWatermark: Int

    private let lock = NSLock()
    private var chunks: [[UInt8]] = []
    private var headOffset = 0
    private var buffered = 0
    private var received = 0
    private var isPaused = false

    private var wake: (@Sendable () -> Void)?
    private var resume: (@Sendable () -> Void)?
    private var tap: (@Sendable ([UInt8]) -> Void)?

    public init(highWatermark: Int = 1 << 20, lowWatermark: Int = 1 << 18) {
        precondition(lowWatermark < highWatermark)
        self.highWatermark = highWatermark
        self.lowWatermark = lowWatermark
    }

    /// Wired up by the connection. `wake` fires when the buffer goes from empty to
    /// non-empty; `resume` fires when a paused producer may read again.
    func connect(wake: @escaping @Sendable () -> Void, resume: @escaping @Sendable () -> Void) {
        lock.withLock {
            self.wake = wake
            self.resume = resume
        }
    }

    /// Sees every byte exactly as it arrives from the server, before the UI drains it, so a
    /// recording is complete even when the terminal is slow or not on screen.
    func setTap(_ tap: (@Sendable ([UInt8]) -> Void)?) {
        lock.withLock { self.tap = tap }
    }

    public var count: Int { lock.withLock { buffered } }

    /// Every byte ever handed to this buffer (for the performance gate's throughput figure).
    public var totalBytes: Int { lock.withLock { received } }

    /// Appends `bytes`. Returns `true` when the producer should keep reading.
    @discardableResult
    func append(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return true }
        let observer = lock.withLock { tap }
        observer?(bytes)
        let (shouldWake, wakeHandler, mayContinue): (Bool, (@Sendable () -> Void)?, Bool) = lock.withLock {
            let wasEmpty = buffered == 0
            chunks.append(bytes)
            received += bytes.count
            buffered += bytes.count
            let mayContinue = buffered < highWatermark
            if !mayContinue { isPaused = true }
            return (wasEmpty, wake, mayContinue)
        }
        if shouldWake { wakeHandler?() }
        return mayContinue
    }

    /// Removes and returns up to `limit` bytes; empty when nothing is buffered.
    public func drain(limit: Int = 128 * 1024) -> [UInt8] {
        let (result, resumeHandler): ([UInt8], (@Sendable () -> Void)?) = lock.withLock {
            var out: [UInt8] = []
            out.reserveCapacity(min(limit, buffered))
            while out.count < limit, let first = chunks.first {
                let available = first.count - headOffset
                let take = min(available, limit - out.count)
                out.append(contentsOf: first[headOffset..<(headOffset + take)])
                if take == available {
                    chunks.removeFirst()
                    headOffset = 0
                } else {
                    headOffset += take
                }
            }
            buffered -= out.count
            let shouldResume = isPaused && buffered <= lowWatermark
            if shouldResume { isPaused = false }
            return (out, shouldResume ? resume : nil)
        }
        resumeHandler?()
        return result
    }
}
