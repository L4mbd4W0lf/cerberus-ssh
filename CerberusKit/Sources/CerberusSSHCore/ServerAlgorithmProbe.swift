import Foundation
import Darwin

/// What an SSH server announces in its `SSH_MSG_KEXINIT` (RFC 4253 §7.1).
public struct ServerAlgorithms: Sendable, Equatable {
    public var keyExchange: [String]
    public var hostKeys: [String]
    public var ciphers: [String]
    /// The MACs it offers client-to-server. Only matter when no AES-GCM cipher is shared.
    public var macs: [String]
    /// The server's identification line, e.g. `SSH-2.0-OpenSSH_9.7`.
    public var identification: String

    public init(keyExchange: [String], hostKeys: [String], ciphers: [String], macs: [String] = [], identification: String = "") {
        self.keyExchange = keyExchange
        self.hostKeys = hostKeys
        self.ciphers = ciphers
        self.macs = macs
        self.identification = identification
    }
}

/// The algorithms SwiftNIO SSH 0.15 can negotiate. There is no extension
/// point, so this list mirrors the library rather than configuring it.
public enum SupportedAlgorithms {
    public static let keyExchange: Set<String> = [
        "curve25519-sha256", "curve25519-sha256@libssh.org",
        "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521",
        "diffie-hellman-group14-sha256", "diffie-hellman-group14-sha1",
    ]
    public static let hostKeys: Set<String> = [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
        "rsa-sha2-512", "rsa-sha2-256", "ssh-rsa",
    ]
    /// AES-GCM needs no separate MAC.
    public static let gcmCiphers: Set<String> = ["aes128-gcm@openssh.com", "aes256-gcm@openssh.com"]
    /// The older ciphers, which also need a MAC from ``macs``.
    public static let legacyCiphers = Set(LegacyTransportProtection.cipherNames)
    public static let macs = Set(LegacyTransportProtection.macNames)
    public static let ciphers: Set<String> = gcmCiphers.union(legacyCiphers)

    /// Plain-language reasons a server cannot be reached, empty when it can.
    public static func incompatibilities(of server: ServerAlgorithms) -> [String] {
        var reasons: [String] = []
        if hostKeys.isDisjoint(with: server.hostKeys) {
            reasons.append(
                "Host key: the server only offers \(list(server.hostKeys)). CerberusSSH supports Ed25519, ECDSA and RSA host keys (not DSA)."
            )
        }
        if keyExchange.isDisjoint(with: server.keyExchange) {
            reasons.append(
                "Key exchange: the server offers \(list(server.keyExchange)). CerberusSSH needs curve25519-sha256, ecdh-sha2-nistp256/384/521 or diffie-hellman-group14-sha256/sha1."
            )
        }
        if ciphers.isDisjoint(with: server.ciphers) {
            reasons.append(
                "Cipher: the server offers \(list(server.ciphers)). CerberusSSH needs AES-GCM (aes128-gcm@openssh.com, aes256-gcm@openssh.com), or AES in CTR or CBC mode (aes128-ctr and so on)."
            )
        }
        // A cipher that is only CTR or CBC also needs a MAC both sides know.
        else if gcmCiphers.isDisjoint(with: server.ciphers), !server.macs.isEmpty, macs.isDisjoint(with: server.macs) {
            reasons.append(
                "MAC: the server offers \(list(server.macs)). With AES-CTR or CBC, CerberusSSH needs hmac-sha2-256, hmac-sha2-512 or hmac-sha1 (or their -etm@openssh.com forms)."
            )
        }
        return reasons
    }

    private static func list(_ names: [String]) -> String {
        names.isEmpty ? "nothing we can read" : names.joined(separator: ", ")
    }
}

/// Reads a server's algorithm lists without authenticating, to explain a failed
/// negotiation. The key-exchange packet is sent in the clear, so this needs only the
/// version banner exchange and one packet. It talks to the SSH server, nothing else.
public enum ServerAlgorithmProbe {
    public static func fetch(
        host: String,
        port: Int,
        timeout: Duration = .seconds(4)
    ) async -> ServerAlgorithms? {
        let seconds = max(1, Int(timeout.components.seconds))
        return await Task.detached(priority: .utility) {
            probe(host: host, port: port, timeoutSeconds: seconds)
        }.value
    }

    // MARK: Blocking implementation

    private static func probe(host: String, port: Int, timeoutSeconds: Int) -> ServerAlgorithms? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &results) == 0, let first = results else { return nil }
        defer { freeaddrinfo(results) }

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                defer { close(fd) }
                var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    return exchange(on: fd)
                }
            }
            cursor = info.pointee.ai_next
        }
        return nil
    }

    private static func exchange(on fd: Int32) -> ServerAlgorithms? {
        // Skip any pre-banner lines, up to the server's "SSH-" identification.
        var identification: String?
        for _ in 0..<32 {
            guard let line = readLine(fd) else { return nil }
            if line.hasPrefix("SSH-") { identification = line; break }
        }
        guard let identification else { return nil }

        let ours = Array("SSH-2.0-CerberusSSH_probe\r\n".utf8)
        guard writeAll(fd, ours) else { return nil }

        guard let header = readExactly(fd, 4) else { return nil }
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length >= 6, length <= 35_000, let packet = readExactly(fd, length) else { return nil }

        let padding = Int(packet[0])
        guard padding < packet.count - 1 else { return nil }
        let payload = Array(packet[1..<(packet.count - padding)])
        guard var algorithms = parseKexInit(payload) else { return nil }
        algorithms.identification = identification
        return algorithms
    }

    static func parseKexInit(_ payload: [UInt8]) -> ServerAlgorithms? {
        guard payload.first == 20, payload.count >= 17 else { return nil }
        var offset = 17   // message type + 16-byte cookie
        var lists: [[String]] = []
        for _ in 0..<10 {
            guard offset + 4 <= payload.count else { return nil }
            let size = payload[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard size >= 0, offset + size <= payload.count else { return nil }
            let text = String(decoding: payload[offset..<(offset + size)], as: UTF8.self)
            lists.append(text.isEmpty ? [] : text.split(separator: ",").map(String.init))
            offset += size
        }
        return ServerAlgorithms(keyExchange: lists[0], hostKeys: lists[1], ciphers: lists[2], macs: lists[4])
    }

    private static func readLine(_ fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 512 {
            guard read(fd, &byte, 1) == 1 else { return nil }
            if byte == 0x0A { break }
            bytes.append(byte)
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + done, count - done) }
            guard n > 0 else { return nil }
            done += n
        }
        return buffer
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var done = 0
        while done < bytes.count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + done, bytes.count - done) }
            guard n > 0 else { return false }
            done += n
        }
        return true
    }
}
