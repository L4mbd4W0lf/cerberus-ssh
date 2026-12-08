import Foundation
import NIOCore
import NIOSSH

/// Remembers the first domain error raised while a connection is being set up.
///
/// When host-key verification or authentication fails, NIOSSH tears the connection
/// down and the caller usually sees a generic channel or I/O error. The delegates
/// report the real cause here, so it can be surfaced (and classified as fatal or
/// recoverable) instead of whatever the closing channel happened to throw.
final class FailureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var first: (any Error)?

    func record(_ error: any Error) {
        lock.withLock { if first == nil { first = error } }
    }

    var firstError: (any Error)? { lock.withLock { first } }
}

/// Completes once the SSH user-authentication phase has finished, and bounds how
/// long the handshake may take.
///
/// Completion is idempotent: the success event, a pipeline error, a closed channel
/// and the watchdog can all race, and an `EventLoopPromise` must only be completed
/// once. The watchdog is paused while the user is looking at a host-key prompt, so
/// a slow human is never mistaken for a stalled server.
final class AuthGate: @unchecked Sendable {
    private let lock = NSLock()
    private let promise: EventLoopPromise<Void>
    private let loop: EventLoop
    private let timeout: TimeAmount
    private var isDone = false
    private var timer: Scheduled<Void>?

    init(loop: EventLoop, timeout: TimeAmount) {
        self.loop = loop
        self.timeout = timeout
        self.promise = loop.makePromise(of: Void.self)
    }

    var future: EventLoopFuture<Void> { promise.futureResult }

    func succeed() { complete(.success(())) }
    func fail(_ error: any Error) { complete(.failure(error)) }

    private func complete(_ result: Result<Void, any Error>) {
        let (shouldComplete, pending): (Bool, Scheduled<Void>?) = lock.withLock {
            guard !isDone else { return (false, nil) }
            isDone = true
            defer { timer = nil }
            return (true, timer)
        }
        // `isDone` was claimed under the lock, so this runs at most once.
        guard shouldComplete else { return }
        pending?.cancel()
        promise.completeWith(result)
    }

    func arm() {
        lock.withLock {
            guard !isDone else { return }
            timer?.cancel()
            timer = loop.scheduleTask(in: timeout) { [weak self] in
                self?.fail(SSHError.timedOut)
            }
        }
    }

    func disarm() {
        let old: Scheduled<Void>? = lock.withLock {
            defer { timer = nil }
            return timer
        }
        old?.cancel()
    }
}

/// Sits behind `NIOSSHHandler` on the transport channel and reports lifecycle
/// events that NIOSSH only publishes as user inbound events.
final class TransportEventHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    private let gate: AuthGate
    private let emit: @Sendable (TerminalEvent) -> Void
    private let diagnostics: DiagnosticSink?

    init(gate: AuthGate, emit: @escaping @Sendable (TerminalEvent) -> Void, diagnostics: DiagnosticSink? = nil) {
        self.gate = gate
        self.emit = emit
        self.diagnostics = diagnostics
    }

    func channelActive(context: ChannelHandlerContext) {
        if let diagnostics {
            func describe(_ address: SocketAddress?) -> String {
                guard let address else { return "unknown" }
                return "\(address.ipAddress ?? "?") port \(address.port ?? 0)"
            }
            diagnostics.log(1, "Connection established to \(describe(context.remoteAddress))")
            diagnostics.log(2, "Local address \(describe(context.localAddress))")
        }
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is UserAuthSuccessEvent:
            diagnostics?.log(1, "Authentication succeeded")
            gate.succeed()
        case let banner as NIOUserAuthBannerEvent:
            diagnostics?.log(1, "Server sent an authentication banner (\(banner.message.utf8.count) bytes)")
            emit(.banner(banner.message))
        default:
            break
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        diagnostics?.log(1, "Transport error: \(error)")
        gate.fail(error)
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        diagnostics?.log(1, "Connection closed")
        gate.fail(ChannelError.ioOnClosedChannel)
        context.fireChannelInactive()
    }
}

/// Lets exactly one of several racing callers proceed.
final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    /// Returns `true` for the first caller only.
    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

/// Lets an inner SSH handshake run *inside* a `direct-tcpip` channel (a jump hop).
///
/// NIOSSH child channels carry `SSHChannelData`, while a `NIOSSHHandler` speaks raw
/// bytes, so this converts in both directions.
final class SSHDataAdapter: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = channelData.data else { return }
        switch channelData.type {
        case .channel:
            context.fireChannelRead(wrapInboundOut(buffer))
        default:
            break   // stderr has no meaning inside a tunnel
        }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(
            wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))),
            promise: promise
        )
    }
}

/// `future`, or a `SSHError.timedOut` failure if it hasn't completed within `timeout`.
func bounded<T: Sendable>(
    _ future: EventLoopFuture<T>,
    on loop: EventLoop,
    after timeout: TimeAmount
) -> EventLoopFuture<T> {
    let result = loop.makePromise(of: T.self)
    let once = OneShot()
    let timer = loop.scheduleTask(in: timeout) {
        if once.claim() { result.fail(SSHError.timedOut) }
    }
    future.whenComplete { outcome in
        timer.cancel()
        if once.claim() { result.completeWith(outcome) }
    }
    return result.futureResult
}
