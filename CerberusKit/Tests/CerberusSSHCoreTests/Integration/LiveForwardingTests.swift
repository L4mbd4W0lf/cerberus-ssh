import Testing
import Foundation
import Darwin
import CerberusVault
@testable import CerberusSSHCore

/// Port forwarding through a real OpenSSH server. The forward's destination
/// is the server's own SSH port, so the banner it sends proves bytes crossed the tunnel.
@Suite("Port forwarding", .serialized, .enabled(if: SSHDFixture.isAvailable))
struct LiveForwardingTests {
    private func connected(_ server: SSHDFixture) async throws -> SSHConnection {
        let connection = SSHConnection(
            target: ConnectionTarget(hostname: "127.0.0.1", port: server.port, username: NSUserName(),
                                     connectTimeout: .seconds(5), handshakeTimeout: .seconds(20)),
            credentials: .privateKey(try OpenSSHKeyParser.parse(pem: server.authorizedKeyPEM)),
            hostKeyStore: InMemoryHostKeyStore(), hostKeyApprover: { _ in true }, verbosity: 1
        )
        try await connection.connect()
        return connection
    }

    /// Typed explicitly: an untyped literal would become `[Int]` and send 8-byte elements.
    private static let socksGreeting: [UInt8] = [0x05, 0x01, 0x00]

    // MARK: Blocking socket helpers (run off the cooperative pool)

    private func tcpConnect(port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if result != 0 { close(fd); return nil }
        return fd
    }

    private func readBytes(_ fd: Int32, atLeast count: Int) -> [UInt8] {
        var collected: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 512)
        while collected.count < count {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            collected += buffer[0..<n]
        }
        return collected
    }

    private func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached { work() }.value
    }

    private func banner(through port: Int) async -> String {
        await blocking {
            guard let fd = self.tcpConnect(port: port) else { return "" }
            defer { close(fd) }
            return String(decoding: self.readBytes(fd, atLeast: 8), as: UTF8.self)
        }
    }

    // MARK: -L

    @Test("A local forward carries bytes to the destination and back")
    func localForward() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)

        let id = try await connection.startLocalForward(bindPort: 0, destinationHost: "127.0.0.1", destinationPort: server.port)
        let port = try #require(await connection.forwardStatuses().first?.boundPort)
        #expect(port > 0)

        let text = await banner(through: port)
        #expect(text.hasPrefix("SSH-2.0-OpenSSH"), "got: \(text)")

        let status = try #require(await connection.forwardStatuses().first { $0.id == id })
        #expect(status.bytesReceived > 0, "counters should record the banner")
        #expect(status.summary == "127.0.0.1:\(port) → 127.0.0.1:\(server.port)")

        await connection.disconnect()
    }

    @Test("Several connections share one forward")
    func concurrentConnections() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        try await connection.startLocalForward(bindPort: 0, destinationHost: "127.0.0.1", destinationPort: server.port)
        let port = try #require(await connection.forwardStatuses().first?.boundPort)

        let banners = await withTaskGroup(of: String.self) { group in
            for _ in 0..<5 { group.addTask { await self.banner(through: port) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(banners.count == 5)
        #expect(banners.allSatisfy { $0.hasPrefix("SSH-2.0-OpenSSH") }, "got: \(banners)")
        await connection.disconnect()
    }

    @Test("Stopping a forward closes its listener")
    func stopForward() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        let id = try await connection.startLocalForward(bindPort: 0, destinationHost: "127.0.0.1", destinationPort: server.port)
        let port = try #require(await connection.forwardStatuses().first?.boundPort)

        await connection.stopForward(id)

        #expect(await connection.forwardStatuses().isEmpty)
        let refused = await blocking { self.tcpConnect(port: port) == nil }
        #expect(refused, "the port should no longer accept connections")
        await connection.disconnect()
    }

    @Test("A port that is already taken is a clear, non-fatal error")
    func bindFailure() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        // The SSH server's own port is certainly in use.
        await #expect(throws: SSHError.self) {
            try await connection.startLocalForward(bindPort: server.port, destinationHost: "127.0.0.1", destinationPort: 22)
        }
        // The session itself is unaffected.
        #expect(await connection.state.value == .active)
        await connection.disconnect()
    }

    @Test("A forward to a closed port drops the client but leaves the session alone")
    func unreachableDestination() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        try await connection.startLocalForward(bindPort: 0, destinationHost: "127.0.0.1", destinationPort: 1)
        let port = try #require(await connection.forwardStatuses().first?.boundPort)

        let text = await banner(through: port)
        #expect(text.isEmpty)
        #expect(await connection.state.value == .active)
        await connection.disconnect()
    }

    @Test("Forwards cannot be started on a connection that isn't live")
    func notConnected() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        await connection.disconnect()
        await #expect(throws: SSHError.notConnected) {
            try await connection.startLocalForward(bindPort: 0, destinationHost: "127.0.0.1", destinationPort: 1)
        }
    }

    @Test("Forwards stop when the session ends")
    func closedWithSession() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        try await connection.startLocalForward(bindPort: 0, destinationHost: "127.0.0.1", destinationPort: server.port)
        let port = try #require(await connection.forwardStatuses().first?.boundPort)

        await connection.disconnect()

        let refused = await blocking { self.tcpConnect(port: port) == nil }
        #expect(refused)
    }

    // MARK: -D

    @Test("A SOCKS5 client reaches an IPv4 destination through the tunnel")
    func socksIPv4() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        try await connection.startDynamicForward(bindPort: 0)
        let proxy = try #require(await connection.forwardStatuses().first?.boundPort)
        let target = server.port

        let result: (greeting: [UInt8], reply: [UInt8], banner: String) = await blocking {
            guard let fd = self.tcpConnect(port: proxy) else { return ([], [], "") }
            defer { close(fd) }
            _ = write(fd, Self.socksGreeting, Self.socksGreeting.count)
            let greeting = self.readBytes(fd, atLeast: 2)
            let request: [UInt8] = [0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, UInt8(target >> 8), UInt8(target & 0xff)]
            _ = write(fd, request, request.count)
            let reply = self.readBytes(fd, atLeast: 10)
            let banner = String(decoding: self.readBytes(fd, atLeast: 8), as: UTF8.self)
            return (greeting, reply, banner)
        }
        #expect(result.greeting == [0x05, 0x00])
        #expect(Array(result.reply.prefix(2)) == [0x05, 0x00], "reply: \(result.reply)")
        #expect(result.banner.hasPrefix("SSH-2.0-OpenSSH"), "got: \(result.banner)")
        await connection.disconnect()
    }

    @Test("A SOCKS5 client can name the destination by hostname")
    func socksDomain() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        try await connection.startDynamicForward(bindPort: 0)
        let proxy = try #require(await connection.forwardStatuses().first?.boundPort)
        let target = server.port

        let banner: String = await blocking {
            guard let fd = self.tcpConnect(port: proxy) else { return "" }
            defer { close(fd) }
            _ = write(fd, Self.socksGreeting, Self.socksGreeting.count)
            _ = self.readBytes(fd, atLeast: 2)
            let name = Array("localhost".utf8)
            let request: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(name.count)] + name + [UInt8(target >> 8), UInt8(target & 0xff)]
            _ = write(fd, request, request.count)
            _ = self.readBytes(fd, atLeast: 10)
            return String(decoding: self.readBytes(fd, atLeast: 8), as: UTF8.self)
        }
        #expect(banner.hasPrefix("SSH-2.0-OpenSSH"), "got: \(banner)")
        await connection.disconnect()
    }

    @Test("A SOCKS5 request to an unreachable destination gets a failure reply")
    func socksUnreachable() async throws {
        let server = try #require(await SSHDFixture.start())
        defer { server.stop() }
        let connection = try await connected(server)
        try await connection.startDynamicForward(bindPort: 0)
        let proxy = try #require(await connection.forwardStatuses().first?.boundPort)

        let reply: [UInt8] = await blocking {
            guard let fd = self.tcpConnect(port: proxy) else { return [] }
            defer { close(fd) }
            _ = write(fd, Self.socksGreeting, Self.socksGreeting.count)
            _ = self.readBytes(fd, atLeast: 2)
            let request: [UInt8] = [0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0, 1]   // port 1: closed
            _ = write(fd, request, request.count)
            return self.readBytes(fd, atLeast: 10)
        }
        #expect(reply.count >= 2 && reply[0] == 0x05 && reply[1] != 0x00, "reply: \(reply)")
        await connection.disconnect()
    }
}
