import Foundation

/// Automatic reconnection rules: exponential backoff from 1 s to a 60 s
/// cap with jitter, at most 10 attempts, and never after a failure that retrying
/// can't fix (authentication, host key, an incompatible server).
public struct ReconnectPolicy: Sendable, Equatable {
    public var maximumAttempts = 10
    public var baseDelay: TimeInterval = 1
    public var maximumDelay: TimeInterval = 60
    /// Fraction of the delay randomised in either direction (0.2 = ±20%).
    public var jitter: Double = 0.2

    public init(maximumAttempts: Int = 10, baseDelay: TimeInterval = 1, maximumDelay: TimeInterval = 60, jitter: Double = 0.2) {
        self.maximumAttempts = maximumAttempts
        self.baseDelay = baseDelay
        self.maximumDelay = maximumDelay
        self.jitter = jitter
    }

    /// The unjittered delay before `attempt` (1-based): 1, 2, 4, 8 … capped.
    public func nominalDelay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt >= 1 else { return 0 }
        let exponent = min(attempt - 1, 20)
        return min(maximumDelay, baseDelay * pow(2, Double(exponent)))
    }

    /// The delay to actually wait. `random` is a unit value in 0...1 (injectable so
    /// tests are deterministic).
    public func delay(forAttempt attempt: Int, random: Double = Double.random(in: 0...1)) -> TimeInterval {
        let nominal = nominalDelay(forAttempt: attempt)
        let spread = (random * 2 - 1) * jitter
        return min(maximumDelay, max(0, nominal * (1 + spread)))
    }

    /// Whether to try again after `reason`, having already made `attemptsMade`.
    public func shouldRetry(after reason: DisconnectReason, attemptsMade: Int) -> Bool {
        reason.isRecoverable && attemptsMade < maximumAttempts
    }
}
