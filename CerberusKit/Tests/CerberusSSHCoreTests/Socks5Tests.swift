import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("SOCKS5 parser")
struct Socks5ParserTests {
    private func greeting(_ methods: [UInt8] = [0x00]) -> [UInt8] { [0x05, UInt8(methods.count)] + methods }

    private func request(addressType: UInt8, address: [UInt8], port: Int, command: UInt8 = 0x01) -> [UInt8] {
        [0x05, command, 0x00, addressType] + address + [UInt8(port >> 8), UInt8(port & 0xff)]
    }

    @Test("Greeting with no-auth is accepted")
    func greetingAccepted() {
        var parser = Socks5Parser()
        #expect(parser.feed(greeting()) == [.reply([0x05, 0x00])])
    }

    @Test("A client offering only authentication methods we don't support is refused")
    func noAcceptableMethod() {
        var parser = Socks5Parser()
        #expect(parser.feed(greeting([0x02])) == [.fail(reply: [0x05, 0xFF])])
    }

    @Test("IPv4 CONNECT")
    func ipv4() {
        var parser = Socks5Parser()
        _ = parser.feed(greeting())
        #expect(parser.feed(request(addressType: 1, address: [10, 0, 0, 7], port: 5432))
            == [.connect(.host("10.0.0.7", port: 5432))])
    }

    @Test("Domain-name CONNECT")
    func domain() {
        var parser = Socks5Parser()
        _ = parser.feed(greeting())
        let name = Array("db.internal".utf8)
        #expect(parser.feed(request(addressType: 3, address: [UInt8(name.count)] + name, port: 443))
            == [.connect(.host("db.internal", port: 443))])
    }

    @Test("IPv6 CONNECT")
    func ipv6() {
        var parser = Socks5Parser()
        _ = parser.feed(greeting())
        var address = [UInt8](repeating: 0, count: 16)
        address[15] = 1
        #expect(parser.feed(request(addressType: 4, address: address, port: 22))
            == [.connect(.host("0:0:0:0:0:0:0:1", port: 22))])
    }

    @Test("Bytes may arrive one at a time")
    func fragmented() {
        var parser = Socks5Parser()
        var events: [Socks5Parser.Event] = []
        let name = Array("example.com".utf8)
        for byte in greeting() + request(addressType: 3, address: [UInt8(name.count)] + name, port: 80) {
            events += parser.feed([byte])
        }
        #expect(events == [.reply([0x05, 0x00]), .connect(.host("example.com", port: 80))])
    }

    @Test("Greeting and request in a single packet")
    func coalesced() {
        var parser = Socks5Parser()
        let events = parser.feed(greeting() + request(addressType: 1, address: [1, 2, 3, 4], port: 9))
        #expect(events == [.reply([0x05, 0x00]), .connect(.host("1.2.3.4", port: 9))])
    }

    @Test("Application data sent right behind the request is preserved, not dropped")
    func leftover() {
        var parser = Socks5Parser()
        let payload = Array("GET / HTTP/1.0\r\n".utf8)
        _ = parser.feed(greeting() + request(addressType: 1, address: [1, 2, 3, 4], port: 80) + payload)
        #expect(parser.leftover == payload)
    }

    @Test("BIND and UDP ASSOCIATE are refused with 'command not supported'")
    func unsupportedCommands() {
        for command: UInt8 in [0x02, 0x03] {
            var parser = Socks5Parser()
            _ = parser.feed(greeting())
            #expect(parser.feed(request(addressType: 1, address: [1, 1, 1, 1], port: 1, command: command))
                == [.fail(reply: Socks5Parser.reply(.commandNotSupported))])
        }
    }

    @Test("An unknown address type is refused")
    func unknownAddressType() {
        var parser = Socks5Parser()
        _ = parser.feed(greeting())
        #expect(parser.feed([0x05, 0x01, 0x00, 0x09, 0, 0, 0, 0]) == [.fail(reply: Socks5Parser.reply(.addressTypeNotSupported))])
    }

    @Test("A SOCKS4 or HTTP client is closed without a reply")
    func wrongVersion() {
        var parser = Socks5Parser()
        #expect(parser.feed([0x04, 0x01, 0x00, 0x50]) == [.fail(reply: nil)])
        var http = Socks5Parser()
        #expect(http.feed(Array("GET / HTTP/1.1\r\n".utf8)) == [.fail(reply: nil)])
    }

    @Test("An empty domain name is rejected")
    func emptyDomain() {
        var parser = Socks5Parser()
        _ = parser.feed(greeting())
        #expect(parser.feed([0x05, 0x01, 0x00, 0x03, 0x00, 0x00, 0x50]) == [.fail(reply: Socks5Parser.reply(.generalFailure))])
    }

    @Test("Reply frames are the right shape")
    func replyShape() {
        let reply = Socks5Parser.reply(.succeeded)
        #expect(reply.count == 10 && reply[0] == 5 && reply[1] == 0 && reply[3] == 1)
    }
}
