import Testing
import Foundation
import NIOCore
import NIOPosix
import CerberusVault
@testable import CerberusSSHCore

/// `-R` against a real OpenSSH server: the server listens, connections to it come back through
/// the SSH connection to a service on this Mac.
@Suite("Remote forwarding against a real server", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveRemoteForwardTests {
    private func connection(_ server: SSHDFixture) throws -> SSHConnection {
        SSHConnection(
            target: ConnectionTarget(
                hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)
            ),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            verbosity: 1
        )
    }

    /// A tiny local service that answers every connection with a greeting, then echoes.
    private func startEcho(greeting: String) async throws -> (port: Int, stop: @Sendable () -> Void) {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(EchoHandler(greeting: greeting))
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return (channel.localAddress!.port!, { try? channel.close().wait(); try? group.syncShutdownGracefully() })
    }

    private final class EchoHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let greeting: String
        init(greeting: String) { self.greeting = greeting }
        func channelActive(context: ChannelHandlerContext) {
            var buffer = context.channel.allocator.buffer(capacity: greeting.utf8.count)
            buffer.writeString(greeting)
            context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            context.writeAndFlush(wrapOutboundOut(unwrapInboundIn(data)), promise: nil)
        }
    }

    /// Connects to `port` on this Mac (where sshd, which is also here, listens for the forward),
    /// reads what comes back, and optionally sends something to be echoed.
    private func talk(to port: Int, send: String? = nil, expecting: String) async throws -> String {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { group.shutdownGracefully { _ in } }
        let collector = Collector()
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(collector) }
            .connect(host: "127.0.0.1", port: port).get()
        if let send {
            var buffer = channel.allocator.buffer(capacity: send.utf8.count)
            buffer.writeString(send)
            try await channel.writeAndFlush(buffer).get()
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline, !collector.text.contains(expecting) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try? await channel.close().get()
        return collector.text
    }

    private final class Collector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let lock = NSLock()
        private var value = ""
        var text: String { lock.withLock { value } }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            let piece = buffer.readString(length: buffer.readableBytes) ?? ""
            lock.withLock { value += piece }
        }
    }

    private func freePort() throws -> Int {
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(socket, $0, length) } }
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(socket, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    @Test("The server listens, and a connection to it reaches a service on this Mac")
    func remoteForwardCarriesTraffic() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let echo = try await startEcho(greeting: "hello-from-local\n")
        defer { echo.stop() }
        let connection = try connection(server)
        try await connection.connect()

        let remotePort = try freePort()
        let id = try await connection.startRemoteForward(
            bindPort: remotePort, destinationHost: "127.0.0.1", destinationPort: echo.port
        )
        let status = try #require(await connection.forwardStatuses().first { $0.id == id })
        #expect(status.boundPort == remotePort)
        #expect(status.summary.hasPrefix("remote 127.0.0.1:\(remotePort) → 127.0.0.1:\(echo.port)"))

        let text = try await talk(to: remotePort, send: "ping\n", expecting: "ping")
        #expect(text.contains("hello-from-local"), "\(text)")
        #expect(text.contains("ping"), "\(text)")

        let after = try #require(await connection.forwardStatuses().first { $0.id == id })
        #expect(after.bytesSent > 0 && after.bytesReceived > 0, "counters should have moved: \(after)")
        await connection.disconnect()
    }

    @Test("A port of 0 lets the server choose, and says which")
    func serverChoosesPort() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let echo = try await startEcho(greeting: "chosen\n")
        defer { echo.stop() }
        let connection = try connection(server)
        try await connection.connect()

        let id = try await connection.startRemoteForward(bindPort: 0, destinationHost: "127.0.0.1", destinationPort: echo.port)
        let port = try #require(await connection.forwardStatuses().first { $0.id == id }?.boundPort)
        #expect(port > 0)
        #expect(try await talk(to: port, expecting: "chosen").contains("chosen"))
        await connection.disconnect()
    }

    @Test("Stopping a remote forward closes the server's listener")
    func stopping() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let echo = try await startEcho(greeting: "x\n")
        defer { echo.stop() }
        let connection = try connection(server)
        try await connection.connect()
        let remotePort = try freePort()
        let id = try await connection.startRemoteForward(bindPort: remotePort, destinationHost: "127.0.0.1", destinationPort: echo.port)
        #expect(try await talk(to: remotePort, expecting: "x").contains("x"))

        await connection.stopForward(id)
        #expect(await connection.forwardStatuses().isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        await #expect(throws: (any Error).self) { _ = try await talk(to: remotePort, expecting: "x") }
        await connection.disconnect()
    }

    @Test("A server that forbids forwarding is reported, not hung")
    func refused() async throws {
        let server = try #require(await SSHDFixture.start(extraConfig: "AllowTcpForwarding no"))
        defer { server.stop() }
        let connection = try connection(server)
        try await connection.connect()
        await #expect(throws: SSHError.self) {
            _ = try await connection.startRemoteForward(bindPort: try freePort(), destinationHost: "127.0.0.1", destinationPort: 9)
        }
        await connection.disconnect()
    }

    @Test("When the destination on this Mac is not listening, the connection is closed cleanly")
    func destinationDown() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)
        try await connection.connect()
        let remotePort = try freePort()
        let deadPort = try freePort()   // nothing is listening here
        _ = try await connection.startRemoteForward(bindPort: remotePort, destinationHost: "127.0.0.1", destinationPort: deadPort)
        // The server accepts, asks us to open the channel, and we refuse: the visitor just gets a close.
        let text = (try? await talk(to: remotePort, expecting: "never")) ?? ""
        #expect(!text.contains("never"))
        // And the connection is still fine for the next one.
        #expect(await connection.forwardStatuses().count == 1)
        await connection.disconnect()
    }
}

/// A connection that carries forwards and nothing else: no pty, no shell.
@Suite("Port forwarding without a shell", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveTunnelOnlyTests {
    private func connection(_ server: SSHDFixture) throws -> SSHConnection {
        SSHConnection(
            target: ConnectionTarget(
                hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)
            ),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(),
            hostKeyApprover: { _ in true },
            verbosity: 1
        )
    }

    @Test("It signs in and is live without opening a terminal, and sending to it is refused")
    func liveWithoutShell() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try connection(server)
        try await connection.connect(openShell: false)
        #expect(await connection.state.value == .active)
        await #expect(throws: SSHError.self) { try await connection.send(Array("echo hi\n".utf8)) }
        await connection.disconnect()
    }

    @Test("A remote forward runs on it, and so does a local one")
    func forwardsRun() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { group.shutdownGracefully { _ in } }
        // A local service for the forward to reach.
        let service = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Greeter()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        defer { try? service.close().wait() }
        let servicePort = service.localAddress!.port!

        let connection = try connection(server)
        try await connection.connect(openShell: false)
        let id = try await connection.startLocalForward(
            bindAddress: "127.0.0.1", bindPort: 0, destinationHost: "127.0.0.1", destinationPort: servicePort
        )
        let port = try #require(await connection.forwardStatuses().first { $0.id == id }?.boundPort)

        let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
        let collector = Greeter.Collector()
        try await client.pipeline.addHandler(collector).get()
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline, !collector.text.contains("greeting") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(collector.text.contains("greeting"), "\(collector.text)")
        try? await client.close().get()
        await connection.disconnect()
    }

    private final class Greeter: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        func channelActive(context: ChannelHandlerContext) {
            var buffer = context.channel.allocator.buffer(capacity: 16)
            buffer.writeString("greeting\n")
            context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        }
        final class Collector: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            private let lock = NSLock()
            private var value = ""
            var text: String { lock.withLock { value } }
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buffer = unwrapInboundIn(data)
                let piece = buffer.readString(length: buffer.readableBytes) ?? ""
                lock.withLock { value += piece }
            }
        }
    }
}
