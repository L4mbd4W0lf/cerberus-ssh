import Foundation
import Darwin
import Crypto

/// A key an ssh-agent holds: its public half and the comment it was added with. The private half never
/// leaves the agent; signing is asked of it.
public struct AgentKey: Sendable, Equatable {
    /// The key as the wire blob (an SSH string with the algorithm name, then the key's numbers).
    public var blob: [UInt8]
    public var comment: String

    public init(blob: [UInt8], comment: String) {
        self.blob = blob
        self.comment = comment
    }

    /// `ssh-ed25519`, `ecdsa-sha2-nistp256`, `ssh-rsa`, `sk-ssh-ed25519@openssh.com`, and so on.
    public var algorithm: String {
        var reader = AgentReader(blob)
        return (try? reader.string()).map { String(decoding: $0, as: UTF8.self) } ?? "unknown"
    }

    /// `SHA256:…`, the same figure `ssh-keygen -l` prints.
    public var fingerprintSHA256: String {
        "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// The `authorized_keys` form, which is how the SSH library reads a public key.
    public var openSSHLine: String { "\(algorithm) \(Data(blob).base64EncodedString())" }

    /// The algorithms this app can authenticate with. Security-key and certificate keys are not among them.
    public var isSupported: Bool {
        ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"].contains(algorithm)
    }
}

public enum SSHAgentError: Error, Equatable, CustomStringConvertible {
    case noSocket
    case cannotConnect(String)
    case timedOut
    case malformed(String)
    /// The agent said no: the key is gone, or the person refused the prompt.
    case refused

    public var description: String {
        switch self {
        case .noSocket:
            "There is no ssh-agent to talk to: SSH_AUTH_SOCK is not set. Start one, or set the agent's socket in Settings ▸ Advanced."
        case .cannotConnect(let path):
            "Could not reach the ssh-agent at \(path). Is it running?"
        case .timedOut:
            "The ssh-agent did not answer in time."
        case .malformed(let what):
            "The ssh-agent sent something unexpected (\(what))."
        case .refused:
            "The ssh-agent would not sign (the key was removed, or the request was refused)."
        }
    }
}

/// Speaks the ssh-agent protocol (draft-miller-ssh-agent) over its Unix socket: list the keys, and ask
/// for a signature. Every call opens its own short connection and is blocking, with a time limit.
public struct SSHAgentClient: Sendable {
    public let socketPath: String
    /// How long to wait for an answer. Generous, because a signature can wait on a person (a Touch ID
    /// or a button on a hardware key).
    public let timeout: TimeInterval

    public init(socketPath: String, timeout: TimeInterval = 30) {
        self.socketPath = socketPath
        self.timeout = timeout
    }

    /// The agent the environment names, or nil.
    public static func fromEnvironment(override: String? = nil, timeout: TimeInterval = 30) -> SSHAgentClient? {
        let configured = (override?.isEmpty == false) ? override : ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        guard let path = configured, !path.isEmpty else { return nil }
        return SSHAgentClient(socketPath: (path as NSString).expandingTildeInPath, timeout: timeout)
    }

    // MARK: Requests

    private static let requestIdentities: UInt8 = 11
    private static let identitiesAnswer: UInt8 = 12
    private static let signRequest: UInt8 = 13
    private static let signResponse: UInt8 = 14
    private static let failure: UInt8 = 5

    /// `SSH_AGENT_RSA_SHA2_256` and `_512`: which hash an RSA signature is made with (none means SHA-1).
    public static let rsaSHA2_256: UInt32 = 2
    public static let rsaSHA2_512: UInt32 = 4

    public func identities() throws -> [AgentKey] {
        let reply = try exchange(type: Self.requestIdentities, body: [])
        guard reply.type == Self.identitiesAnswer else {
            throw reply.type == Self.failure ? SSHAgentError.refused : SSHAgentError.malformed("type \(reply.type)")
        }
        var reader = AgentReader(reply.body)
        let count = try reader.u32()
        guard count <= 1_000 else { throw SSHAgentError.malformed("\(count) keys") }
        var keys: [AgentKey] = []
        for _ in 0..<count {
            let blob = try reader.string()
            let comment = String(decoding: try reader.string(), as: UTF8.self)
            keys.append(AgentKey(blob: blob, comment: comment))
        }
        return keys
    }

    /// The signature blob for `data` made with `key`: an SSH string with the algorithm's name, then one
    /// with the signature itself, ready to put in a user-auth request.
    public func sign(_ data: [UInt8], with key: AgentKey, flags: UInt32 = 0) throws -> [UInt8] {
        var body = AgentWriter()
        body.string(key.blob)
        body.string(data)
        body.u32(flags)
        let reply = try exchange(type: Self.signRequest, body: body.bytes)
        guard reply.type == Self.signResponse else {
            throw reply.type == Self.failure ? SSHAgentError.refused : SSHAgentError.malformed("type \(reply.type)")
        }
        var reader = AgentReader(reply.body)
        return try reader.string()
    }

    // MARK: The wire

    private func exchange(type: UInt8, body: [UInt8]) throws -> (type: UInt8, body: [UInt8]) {
        let fd = try connect()
        defer { Darwin.close(fd) }
        let deadline = Date().addingTimeInterval(timeout)

        var message = AgentWriter()
        message.u32(UInt32(body.count + 1))
        message.byte(type)
        message.raw(body)
        try writeAll(fd, message.bytes, deadline: deadline)

        let length = try readExactly(fd, 4, deadline: deadline).reduce(0) { Int($0) << 8 | Int($1) }
        guard length >= 1, length <= 256 * 1024 else { throw SSHAgentError.malformed("length \(length)") }
        let reply = try readExactly(fd, length, deadline: deadline)
        return (reply[0], Array(reply.dropFirst()))
    }

    private func connect() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHAgentError.cannotConnect(socketPath) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard socketPath.utf8.count < capacity else { Darwin.close(fd); throw SSHAgentError.cannotConnect(socketPath) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in socketPath.utf8.enumerated() { buffer[index] = byte }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { Darwin.close(fd); throw SSHAgentError.cannotConnect(socketPath) }
        return fd
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8], deadline: Date) throws {
        var sent = 0
        while sent < bytes.count {
            try wait(fd, events: Int16(POLLOUT), deadline: deadline)
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
            if count < 0 { if errno == EINTR || errno == EAGAIN { continue }; throw SSHAgentError.cannotConnect(socketPath) }
            sent += count
        }
    }

    private func readExactly(_ fd: Int32, _ count: Int, deadline: Date) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            try wait(fd, events: Int16(POLLIN), deadline: deadline)
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, count - got) }
            if n == 0 { throw SSHAgentError.malformed("the agent closed the connection") }
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; throw SSHAgentError.cannotConnect(socketPath) }
            got += n
        }
        return buffer
    }

    private func wait(_ fd: Int32, events: Int16, deadline: Date) throws {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw SSHAgentError.timedOut }
        var poller = pollfd(fd: fd, events: events, revents: 0)
        let result = poll(&poller, 1, Int32(min(remaining * 1000, Double(Int32.max))))
        if result == 0 { throw SSHAgentError.timedOut }
        if result < 0, errno != EINTR { throw SSHAgentError.cannotConnect(socketPath) }
    }
}

// MARK: Wire primitives

struct AgentWriter {
    private(set) var bytes: [UInt8] = []
    mutating func byte(_ value: UInt8) { bytes.append(value) }
    mutating func raw(_ value: [UInt8]) { bytes += value }
    mutating func u32(_ value: UInt32) { for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((value >> UInt32(shift)) & 0xff)) } }
    mutating func string(_ value: [UInt8]) { u32(UInt32(value.count)); bytes += value }
}

struct AgentReader {
    private let bytes: [UInt8]
    private var offset = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func u32() throws -> UInt32 {
        guard bytes.count - offset >= 4 else { throw SSHAgentError.malformed("a reply ends early") }
        defer { offset += 4 }
        return bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func string() throws -> [UInt8] {
        let length = Int(try u32())
        guard length >= 0, bytes.count - offset >= length else { throw SSHAgentError.malformed("a reply ends early") }
        defer { offset += length }
        return Array(bytes[offset..<offset + length])
    }
}
