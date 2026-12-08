import Testing
import Foundation
import Darwin
@testable import CerberusSSHCore

/// A one-purpose agent on a Unix socket in this process: answers each connection from a closure.
final class FakeAgent: @unchecked Sendable {
    let path: String
    private let listener: Int32
    private let thread: Thread
    private let log = RequestLog()

    var received: [(type: UInt8, body: [UInt8])] { log.all }

    /// `reply` gets the request and returns the bytes to send back, or nil to send nothing at all.
    init(reply: @escaping @Sendable (UInt8, [UInt8]) -> [UInt8]?) throws {
        let path = "/tmp/cag-\(UUID().uuidString.prefix(8)).sock"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        self.path = path
        listener = fd
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in path.utf8.enumerated() { buffer[i] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else { throw SSHAgentError.cannotConnect(path) }
        let log = self.log
        thread = Thread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                var header = [UInt8](repeating: 0, count: 4)
                guard read(client, &header, 4) == 4 else { close(client); continue }
                let length = header.reduce(0) { Int($0) << 8 | Int($1) }
                var body = [UInt8](repeating: 0, count: length)
                var got = 0
                while got < length { let n = body.withUnsafeMutableBytes { read(client, $0.baseAddress! + got, length - got) }; if n <= 0 { break }; got += n }
                log.add(body[0], Array(body.dropFirst()))
                if let answer = reply(body[0], Array(body.dropFirst())) {
                    var framed = AgentWriter(); framed.u32(UInt32(answer.count)); framed.raw(answer)
                    _ = framed.bytes.withUnsafeBytes { write(client, $0.baseAddress!, framed.bytes.count) }
                    close(client)
                } else {
                    Thread.sleep(forTimeInterval: 1)   // say nothing, so the client's time limit is what ends it
                    close(client)
                }
            }
        }
        thread.start()
    }

    deinit { close(listener); unlink(path) }
}

final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [(type: UInt8, body: [UInt8])] = []
    func add(_ type: UInt8, _ body: [UInt8]) { lock.withLock { requests.append((type, body)) } }
    var all: [(type: UInt8, body: [UInt8])] { lock.withLock { requests } }
}

@Suite("ssh-agent client", .serialized)
struct SSHAgentClientTests {
    private static func blob(_ algorithm: String, _ payload: [UInt8]) -> [UInt8] {
        var w = AgentWriter(); w.string(Array(algorithm.utf8)); w.string(payload); return w.bytes
    }

    private static func identitiesAnswer(_ keys: [AgentKey]) -> [UInt8] {
        var w = AgentWriter(); w.byte(12); w.u32(UInt32(keys.count))
        for key in keys { w.string(key.blob); w.string(Array(key.comment.utf8)) }
        return w.bytes
    }

    @Test("Lists the keys with their comments, kinds and fingerprints")
    func lists() throws {
        let keys = [AgentKey(blob: Self.blob("ssh-ed25519", [1, 2, 3]), comment: "work laptop"),
                    AgentKey(blob: Self.blob("sk-ssh-ed25519@openssh.com", [9]), comment: "security key")]
        let agent = try FakeAgent { type, _ in type == 11 ? Self.identitiesAnswer(keys) : [5] }
        let found = try SSHAgentClient(socketPath: agent.path).identities()
        #expect(found == keys)
        #expect(found[0].algorithm == "ssh-ed25519" && found[0].isSupported)
        #expect(found[1].algorithm == "sk-ssh-ed25519@openssh.com" && !found[1].isSupported)
        #expect(found[0].fingerprintSHA256.hasPrefix("SHA256:") && !found[0].fingerprintSHA256.contains("="))
        #expect(found[0].openSSHLine == "ssh-ed25519 \(Data(found[0].blob).base64EncodedString())")
    }

    @Test("A sign request carries the key, the data and the flags, and returns the signature blob")
    func signs() throws {
        let key = AgentKey(blob: Self.blob("ssh-ed25519", [7]), comment: "k")
        let signature = Self.blob("ssh-ed25519", [0xAA, 0xBB])
        let agent = try FakeAgent { type, _ in
            var w = AgentWriter(); w.byte(14); w.string(signature); return type == 13 ? w.bytes : [5]
        }
        let result = try SSHAgentClient(socketPath: agent.path).sign([1, 2, 3, 4], with: key, flags: SSHAgentClient.rsaSHA2_512)
        #expect(result == signature)

        var reader = AgentReader(agent.received[0].body)
        #expect(agent.received[0].type == 13)
        #expect(try reader.string() == key.blob)
        #expect(try reader.string() == [1, 2, 3, 4])
        #expect(try reader.u32() == 4)
    }

    @Test("A failure from the agent is a refusal")
    func refusal() throws {
        let agent = try FakeAgent { _, _ in [5] }
        #expect(throws: SSHAgentError.refused) {
            _ = try SSHAgentClient(socketPath: agent.path).sign([1], with: AgentKey(blob: Self.blob("ssh-ed25519", [1]), comment: ""))
        }
    }

    @Test("Nothing listening is reported as unreachable, and a silent agent as a time-out")
    func unreachableAndSilent() throws {
        #expect(throws: SSHAgentError.cannotConnect("/tmp/definitely-not-an-agent.sock")) {
            _ = try SSHAgentClient(socketPath: "/tmp/definitely-not-an-agent.sock").identities()
        }
        let silent = try FakeAgent { _, _ in nil }
        #expect(throws: SSHAgentError.timedOut) { _ = try SSHAgentClient(socketPath: silent.path, timeout: 0.3).identities() }
    }

    @Test("Garbage is refused rather than trusted")
    func garbage() throws {
        let tooMany = try FakeAgent { _, _ in var w = AgentWriter(); w.byte(12); w.u32(5_000); return w.bytes }
        #expect(throws: SSHAgentError.self) { _ = try SSHAgentClient(socketPath: tooMany.path).identities() }
        let truncated = try FakeAgent { _, _ in var w = AgentWriter(); w.byte(12); w.u32(1); w.u32(99); return w.bytes }
        #expect(throws: SSHAgentError.self) { _ = try SSHAgentClient(socketPath: truncated.path).identities() }
        let wrongType = try FakeAgent { _, _ in [99] }
        #expect(throws: SSHAgentError.self) { _ = try SSHAgentClient(socketPath: wrongType.path).identities() }
    }

    @Test("The socket comes from SSH_AUTH_SOCK unless one is given")
    func socketChoice() {
        #expect(SSHAgentClient.fromEnvironment(override: "/x/agent.sock")?.socketPath == "/x/agent.sock")
        #expect(SSHAgentClient.fromEnvironment(override: "~/a.sock")?.socketPath.hasPrefix("/") == true)
    }
}
