import Foundation

/// An incremental SOCKS5 server-side parser (RFC 1928), for `-D` dynamic forwarding.
/// Pure bytes in, events out, so the protocol can be tested without
/// sockets.
///
/// Only what an SSH dynamic forward needs: no authentication, and the CONNECT command.
struct Socks5Parser {
    enum Destination: Equatable {
        case host(String, port: Int)
    }

    enum Event: Equatable {
        /// Send these bytes back to the client.
        case reply([UInt8])
        /// The client asked to reach this destination.
        case connect(Destination)
        /// The client broke the protocol or asked for something unsupported; send the
        /// reply (if any) and close.
        case fail(reply: [UInt8]?)
    }

    private enum State { case greeting, request, done }
    private var state = State.greeting
    private var buffer: [UInt8] = []

    /// SOCKS5 reply codes (RFC 1928 §6).
    enum ReplyCode: UInt8 {
        case succeeded = 0
        case generalFailure = 1
        case notAllowed = 2
        case networkUnreachable = 3
        case hostUnreachable = 4
        case connectionRefused = 5
        case commandNotSupported = 7
        case addressTypeNotSupported = 8
    }

    /// `05 <code> 00 01 0.0.0.0 0`: the bound address is meaningless for a tunnel.
    static func reply(_ code: ReplyCode) -> [UInt8] {
        [0x05, code.rawValue, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
    }

    /// Bytes that arrived after the request, once the handshake is done. The caller
    /// forwards these down the tunnel.
    private(set) var leftover: [UInt8] = []

    mutating func feed(_ bytes: [UInt8]) -> [Event] {
        guard state != .done else { leftover += bytes; return [] }
        buffer += bytes
        var events: [Event] = []

        if state == .greeting {
            guard buffer.count >= 2 else { return events }
            guard buffer[0] == 0x05 else { state = .done; return [.fail(reply: nil)] }
            let methodCount = Int(buffer[1])
            guard buffer.count >= 2 + methodCount else { return events }
            let methods = Array(buffer[2..<(2 + methodCount)])
            buffer.removeFirst(2 + methodCount)
            guard methods.contains(0x00) else {
                state = .done
                return [.fail(reply: [0x05, 0xFF])]          // no acceptable method
            }
            state = .request
            events.append(.reply([0x05, 0x00]))
        }

        if state == .request {
            guard buffer.count >= 4 else { return events }
            guard buffer[0] == 0x05 else { state = .done; return events + [.fail(reply: nil)] }
            guard buffer[1] == 0x01 else {
                state = .done
                return events + [.fail(reply: Self.reply(.commandNotSupported))]
            }

            let addressType = buffer[3]
            var offset = 4
            let host: String
            switch addressType {
            case 0x01:                                         // IPv4
                guard buffer.count >= offset + 4 + 2 else { return events }
                host = buffer[offset..<(offset + 4)].map(String.init).joined(separator: ".")
                offset += 4
            case 0x03:                                         // domain name
                guard buffer.count >= offset + 1 else { return events }
                let length = Int(buffer[offset])
                guard length > 0 else { state = .done; return events + [.fail(reply: Self.reply(.generalFailure))] }
                guard buffer.count >= offset + 1 + length + 2 else { return events }
                host = String(decoding: buffer[(offset + 1)..<(offset + 1 + length)], as: UTF8.self)
                offset += 1 + length
            case 0x04:                                         // IPv6
                guard buffer.count >= offset + 16 + 2 else { return events }
                let groups = stride(from: 0, to: 16, by: 2).map { index -> String in
                    String(format: "%x", (Int(buffer[offset + index]) << 8) | Int(buffer[offset + index + 1]))
                }
                host = groups.joined(separator: ":")
                offset += 16
            default:
                state = .done
                return events + [.fail(reply: Self.reply(.addressTypeNotSupported))]
            }

            let port = (Int(buffer[offset]) << 8) | Int(buffer[offset + 1])
            offset += 2
            leftover = Array(buffer[offset...])
            buffer = []
            state = .done
            events.append(.connect(.host(host, port: port)))
        }
        return events
    }
}
