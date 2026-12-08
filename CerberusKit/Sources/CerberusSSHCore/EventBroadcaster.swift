import Foundation

/// Fan-out for ``TerminalEvent``.
///
/// A bare `AsyncStream` has exactly one useful consumer: two `for await` loops
/// over the same stream race, and each event is delivered to whichever loop
/// happens to be waiting. A session needs at least two consumers — the terminal
/// emulator, which wants `.outputAvailable`, and the UI, which wants state and host-key
/// decisions — so every subscriber gets its own stream here.
///
/// Subscribers that attach after the connection has started would otherwise miss
/// the state history, banner and host-key decisions, so a bounded replay buffer of
/// lifecycle events is handed to each new subscriber. Terminal bytes do not travel
/// through here; they are held losslessly in ``OutputBuffer``.
public final class EventBroadcaster: @unchecked Sendable {
    private struct Subscriber {
        let id: UInt64
        let continuation: AsyncStream<TerminalEvent>.Continuation
    }

    private let lock = NSLock()
    private var subscribers: [Subscriber] = []
    private var replay: [TerminalEvent] = []
    private var nextID: UInt64 = 0
    private var isFinished = false

    private let replayLimit: Int

    public init(replayLimit: Int = 2048) {
        self.replayLimit = replayLimit
    }

    deinit {
        finish()
    }

    /// Delivers `event` to every current subscriber and records it for future ones.
    public func yield(_ event: TerminalEvent) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        if event.isReplayable {
            replay.append(event)
            if replay.count > replayLimit {
                replay.removeFirst(replay.count - replayLimit)
            }
        }
        let targets = subscribers
        lock.unlock()

        for target in targets {
            target.continuation.yield(event)
        }
    }

    /// Ends every subscriber's stream. Idempotent.
    public func finish() {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        let targets = subscribers
        subscribers.removeAll()
        replay.removeAll()
        lock.unlock()

        for target in targets {
            target.continuation.finish()
        }
    }

    /// A new independent stream, primed with the replay buffer.
    public func subscribe() -> AsyncStream<TerminalEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            lock.lock()

            if isFinished {
                lock.unlock()
                continuation.finish()
                return
            }

            let id = nextID
            nextID += 1
            let backlog = replay
            subscribers.append(Subscriber(id: id, continuation: continuation))
            lock.unlock()

            for event in backlog {
                continuation.yield(event)
            }

            continuation.onTermination = { [weak self] _ in
                self?.removeSubscriber(id)
            }
        }
    }

    private func removeSubscriber(_ id: UInt64) {
        lock.lock()
        subscribers.removeAll { $0.id == id }
        lock.unlock()
    }
}
