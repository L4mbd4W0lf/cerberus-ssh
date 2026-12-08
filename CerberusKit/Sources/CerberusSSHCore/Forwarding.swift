import Foundation
import CerberusModels
import NIOCore
import NIOPosix
import NIOSSH

/// What the UI shows for one active forward.
public struct ForwardStatus: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case local(destinationHost: String, destinationPort: Int)
        case dynamic
        /// `-R`: the server listens, and each connection is tunnelled back to a local destination.
        case remote(destinationHost: String, destinationPort: Int)
    }

    public var id: UUID
    public var kind: Kind
    public var bindAddress: String
    public var boundPort: Int
    public var bytesSent: Int
    public var bytesReceived: Int
    public var activeConnections: Int

    /// `127.0.0.1:8080 → db:5432` or `127.0.0.1:1080 (SOCKS5)`.
    public var summary: String {
        switch kind {
        case .local(let host, let port): "\(bindAddress):\(boundPort) → \(host):\(port)"
        case .dynamic: "\(bindAddress):\(boundPort) (SOCKS5)"
        case .remote(let host, let port): "remote \(bindAddress):\(boundPort) → \(host):\(port)"
        }
    }
}

/// Byte and connection counters shared by every connection of one forward.
final class ForwardCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = 0
    private var received = 0
    private var active = 0

    func addSent(_ n: Int) { lock.withLock { sent += n } }
    func addReceived(_ n: Int) { lock.withLock { received += n } }
    func opened() { lock.withLock { active += 1 } }
    func closed() { lock.withLock { active = max(0, active - 1) } }
    var snapshot: (sent: Int, received: Int, active: Int) { lock.withLock { (sent, received, active) } }
}

/// Relays bytes between a local socket and an SSH `direct-tcpip` channel.
///
/// Both ends live on the SSH transport's event loop (the listener is bound on it), so
/// the two handlers call each other directly with no locking. Read back-pressure is
/// propagated: if one side can't accept more, the other stops reading.
final class RelayHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    enum Direction { case outbound, inbound }   // local → remote, remote → local

    private let direction: Direction
    private let counters: ForwardCounters
    private var partner: RelayHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    private init(direction: Direction, counters: ForwardCounters) {
        self.direction = direction
        self.counters = counters
    }

    /// `(local, remote)`: the handler for the local socket and for the SSH channel.
    static func pair(counters: ForwardCounters) -> (local: RelayHandler, remote: RelayHandler) {
        let local = RelayHandler(direction: .outbound, counters: counters)
        let remote = RelayHandler(direction: .inbound, counters: counters)
        local.partner = remote
        remote.partner = local
        return (local, remote)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if direction == .outbound { counters.opened() }
        // The partner may have deferred its first read because this side did not exist
        // yet. Nothing else would ever wake it, so do so now.
        partner?.partnerBecameWritable()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        if direction == .outbound { counters.closed() }
        self.context = nil
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        switch direction {
        case .outbound: counters.addSent(buffer.readableBytes)
        case .inbound: counters.addReceived(buffer.readableBytes)
        }
        partner?.partnerWrite(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
        context.fireChannelReadComplete()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerCloseFull()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerWriteEOF()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        CerberusLog.warning("forwarding", "a forwarded connection failed and was closed: \(CerberusLog.describe(error))")
        partner?.partnerCloseFull()
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
        context.fireChannelWritabilityChanged()
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.isWritable { context.read() } else { pendingRead = true }
    }

    // MARK: Called by the partner

    private var isWritable: Bool { context?.channel.isWritable ?? false }

    private func partnerWrite(_ data: NIOAny) { context?.write(data, promise: nil) }
    private func partnerFlush() { context?.flush() }
    private func partnerWriteEOF() { context?.close(mode: .output, promise: nil) }
    private func partnerCloseFull() { context?.close(promise: nil) }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }
}

/// SOCKS5 front end for a dynamic forward. Parses the greeting and CONNECT request,
/// opens the tunnel, answers the client, and then hands over to the relay.
final class Socks5Handler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private var parser = Socks5Parser()
    private let openTunnel: @Sendable (String, Int, Channel) -> EventLoopFuture<RelayHandler>
    private let counters: ForwardCounters
    private var relay: RelayHandler?

    init(
        counters: ForwardCounters,
        openTunnel: @escaping @Sendable (String, Int, Channel) -> EventLoopFuture<RelayHandler>
    ) {
        self.counters = counters
        self.openTunnel = openTunnel
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        for event in parser.feed(Array(buffer.readableBytesView)) {
            switch event {
            case .reply(let bytes):
                send(bytes, on: context)

            case .fail(let reply):
                if let reply { send(reply, on: context) }
                context.close(promise: nil)
                return

            case .connect(.host(let host, let port)):
                let leftover = parser.leftover
                let channel = context.channel
                // The context belongs to this channel's event loop; the futures below complete on it.
                let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
                // No further reads until the tunnel is up, so nothing is lost.
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenSuccess { }
                openTunnel(host, port, channel).whenComplete { [self] result in
                    let context = bound.value
                    switch result {
                    case .success(let localRelay):
                        send(Socks5Parser.reply(.succeeded), on: context)
                        // Replace this handler with the relay and resume reading.
                        context.pipeline.addHandler(localRelay, position: .last).whenComplete { _ in
                            let context = bound.value
                            context.pipeline.removeHandler(self, promise: nil)
                            if !leftover.isEmpty {
                                var pending = context.channel.allocator.buffer(capacity: leftover.count)
                                pending.writeBytes(leftover)
                                context.pipeline.syncOperations.fireChannelRead(NIOAny(pending))
                            }
                            context.channel.setOption(ChannelOptions.autoRead, value: true).whenSuccess { }
                            context.channel.read()
                        }
                    case .failure:
                        send(Socks5Parser.reply(.hostUnreachable), on: context)
                        context.close(promise: nil)
                    }
                }
            }
        }
    }

    private func send(_ bytes: [UInt8], on context: ChannelHandlerContext) {
        var out = context.channel.allocator.buffer(capacity: bytes.count)
        out.writeBytes(bytes)
        context.writeAndFlush(NIOAny(out), promise: nil)
    }
}

/// A listening socket whose connections are tunnelled over SSH.
final class ForwardListener: @unchecked Sendable {
    let id = UUID()
    let kind: ForwardStatus.Kind
    let bindAddress: String
    let counters = ForwardCounters()
    private(set) var channel: Channel?

    /// NIOSSH's handler may only be used on its own event loop; the listener is bound
    /// on that same loop.
    private let handler: NIOLoopBound<NIOSSHHandler>

    init(kind: ForwardStatus.Kind, bindAddress: String, handler: NIOLoopBound<NIOSSHHandler>) {
        self.kind = kind
        self.bindAddress = bindAddress
        self.handler = handler
    }

    var status: ForwardStatus {
        let counts = counters.snapshot
        return ForwardStatus(
            id: id, kind: kind, bindAddress: bindAddress,
            boundPort: channel?.localAddress?.port ?? 0,
            bytesSent: counts.sent, bytesReceived: counts.received, activeConnections: counts.active
        )
    }

    func bind(on loop: EventLoop, port: Int) async throws {
        let bootstrap = ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [self] local in initialise(local) }
        channel = try await bootstrap.bind(host: bindAddress, port: port).get()
    }

    func close() async {
        try? await channel?.close().get()
        channel = nil
    }

    // MARK: Per-connection

    private func initialise(_ local: Channel) -> EventLoopFuture<Void> {
        switch kind {
        case .local(let host, let port):
            return openTunnel(host: host, port: port, from: local).flatMap { relay in
                local.pipeline.addHandler(relay)
            }
        case .remote:
            // A remote forward is not a local listener; see ``RemoteForward``.
            return local.eventLoop.makeFailedFuture(SSHError.channelRejected("not a local forward"))
        case .dynamic:
            return local.eventLoop.makeCompletedFuture {
                let socks = Socks5Handler(counters: self.counters) { [self] host, port, local in
                    openTunnel(host: host, port: port, from: local)
                }
                try local.pipeline.syncOperations.addHandler(socks)
            }
        }
    }

    /// Opens a `direct-tcpip` channel to `host:port` and returns the handler for the
    /// *local* side, with the remote side already installed on the SSH channel.
    private func openTunnel(host: String, port: Int, from local: Channel) -> EventLoopFuture<RelayHandler> {
        let loop = local.eventLoop
        let origin = local.remoteAddress ?? (try? SocketAddress(ipAddress: "127.0.0.1", port: 0))
        guard let origin else { return loop.makeFailedFuture(SSHError.channelRejected("no originator address")) }
        let (localRelay, remoteRelay) = RelayHandler.pair(counters: counters)

        let promise = loop.makePromise(of: Channel.self)
        handler.value.createChannel(
            promise,
            channelType: .directTCPIP(.init(targetHost: host, targetPort: port, originatorAddress: origin))
        ) { child, _ in
            child.eventLoop.makeCompletedFuture {
                try child.pipeline.syncOperations.addHandlers([SSHDataAdapter(), remoteRelay])
            }
        }
        return bounded(promise.futureResult, on: loop, after: .seconds(15)).map { _ in localRelay }
    }
}

// MARK: - Remote forwarding (-R)

/// One `-R` forward the server is listening for. The server accepts connections on
/// `bindAddress:boundPort` and opens a `forwarded-tcpip` channel to us for each, which is
/// tunnelled to `destinationHost:destinationPort` on this Mac.
final class RemoteForward: @unchecked Sendable {
    let id = UUID()
    let bindAddress: String
    let boundPort: Int
    let destinationHost: String
    let destinationPort: Int
    let counters = ForwardCounters()

    init(bindAddress: String, boundPort: Int, destinationHost: String, destinationPort: Int) {
        self.bindAddress = bindAddress
        self.boundPort = boundPort
        self.destinationHost = destinationHost
        self.destinationPort = destinationPort
    }

    var status: ForwardStatus {
        let counts = counters.snapshot
        return ForwardStatus(
            id: id, kind: .remote(destinationHost: destinationHost, destinationPort: destinationPort),
            bindAddress: bindAddress, boundPort: boundPort,
            bytesSent: counts.sent, bytesReceived: counts.received, activeConnections: counts.active
        )
    }
}

/// Which remote forwards are active, looked up by the server's listening port when a
/// `forwarded-tcpip` channel arrives. Read on the SSH event loop, written from the connection.
final class RemoteForwardTable: @unchecked Sendable {
    private let lock = NSLock()
    private var forwards: [Int: RemoteForward] = [:]

    func add(_ forward: RemoteForward) { lock.withLock { forwards[forward.boundPort] = forward } }
    func remove(_ forward: RemoteForward) { lock.withLock { if forwards[forward.boundPort]?.id == forward.id { forwards[forward.boundPort] = nil } } }
    func removeAll() { lock.withLock { forwards.removeAll() } }
    func forward(forPort port: Int) -> RemoteForward? { lock.withLock { forwards[port] } }
}

/// What to do with a channel the *server* opens: only `forwarded-tcpip`, only for a port we asked
/// it to listen on, and only by connecting to the destination the user configured. Anything else
/// is refused, so a server cannot make this Mac connect somewhere the user did not choose.
func remoteForwardInitializer(
    table: RemoteForwardTable, diagnostics: DiagnosticSink
) -> @Sendable (Channel, SSHChannelType) -> EventLoopFuture<Void> {
    { child, type in
        let loop = child.eventLoop
        guard case .forwardedTCPIP(let parameters) = type else {
            diagnostics.log(1, "Refused a channel the server opened that is not a forwarded connection")
            return loop.makeFailedFuture(SSHError.channelRejected("unexpected channel type"))
        }
        guard let forward = table.forward(forPort: parameters.listeningPort) else {
            diagnostics.log(1, "Refused a forwarded connection for port \(parameters.listeningPort): no such remote forward")
            return loop.makeFailedFuture(SSHError.channelRejected("no remote forward on port \(parameters.listeningPort)"))
        }
        diagnostics.log(2, "Forwarded connection from \(parameters.originatorAddress) to port \(parameters.listeningPort)")

        let (localRelay, remoteRelay) = RelayHandler.pair(counters: forward.counters)
        let connect = ClientBootstrap(group: loop)
            .connectTimeout(.seconds(10))
            .connect(host: forward.destinationHost, port: forward.destinationPort)
        return connect.flatMap { local in
            child.pipeline.addHandlers([SSHDataAdapter(), remoteRelay]).flatMap {
                local.pipeline.addHandler(localRelay)
            }.flatMapError { error in
                local.close(promise: nil)
                return loop.makeFailedFuture(error)
            }
        }.flatMapError { error in
            diagnostics.log(1, "Could not reach \(forward.destinationHost):\(forward.destinationPort) for a remote forward: \(error)")
            return loop.makeFailedFuture(error)
        }
    }
}
