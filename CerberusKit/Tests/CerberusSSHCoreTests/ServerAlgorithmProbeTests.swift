import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("Server algorithm diagnosis")
struct ServerAlgorithmProbeTests {
    private func kexInit(_ lists: [String]) -> [UInt8] {
        var bytes: [UInt8] = [20] + [UInt8](repeating: 7, count: 16)
        for list in lists {
            let utf8 = Array(list.utf8)
            bytes += [UInt8(utf8.count >> 24), UInt8((utf8.count >> 16) & 0xff), UInt8((utf8.count >> 8) & 0xff), UInt8(utf8.count & 0xff)]
            bytes += utf8
        }
        return bytes + [0, 0, 0, 0, 0]
    }

    @Test("A KEXINIT is parsed into its algorithm lists")
    func parses() throws {
        let lists = ["curve25519-sha256,ecdh-sha2-nistp256", "ssh-rsa,rsa-sha2-512", "aes256-ctr,aes256-gcm@openssh.com",
                     "aes256-ctr", "hmac-sha2-256", "hmac-sha2-256", "none", "none", "", ""]
        let parsed = try #require(ServerAlgorithmProbe.parseKexInit(kexInit(lists)))
        #expect(parsed.keyExchange == ["curve25519-sha256", "ecdh-sha2-nistp256"])
        #expect(parsed.hostKeys == ["ssh-rsa", "rsa-sha2-512"])
        #expect(parsed.ciphers == ["aes256-ctr", "aes256-gcm@openssh.com"])
    }

    @Test("Malformed or truncated packets are rejected, not trusted")
    func rejectsGarbage() {
        #expect(ServerAlgorithmProbe.parseKexInit([]) == nil)
        #expect(ServerAlgorithmProbe.parseKexInit([21] + [UInt8](repeating: 0, count: 40)) == nil)
        #expect(ServerAlgorithmProbe.parseKexInit(Array(kexInit(["a", "b", "c"]).prefix(30))) == nil)
        // A list length that runs past the end of the packet.
        #expect(ServerAlgorithmProbe.parseKexInit([20] + [UInt8](repeating: 0, count: 16) + [0xFF, 0xFF, 0xFF, 0xFF]) == nil)
    }

    @Test("A compatible server has no incompatibilities")
    func compatible() {
        let server = ServerAlgorithms(keyExchange: ["curve25519-sha256"], hostKeys: ["ssh-rsa", "ssh-ed25519"], ciphers: ["aes256-gcm@openssh.com"])
        #expect(SupportedAlgorithms.incompatibilities(of: server).isEmpty)
    }

    @Test("Each missing category is named separately")
    func reasons() {
        let server = ServerAlgorithms(keyExchange: ["diffie-hellman-group1-sha1"], hostKeys: ["ssh-dss"], ciphers: ["3des-cbc"])
        let reasons = SupportedAlgorithms.incompatibilities(of: server)
        #expect(reasons.count == 3)
        #expect(reasons[0].hasPrefix("Host key"))
        #expect(reasons[1].hasPrefix("Key exchange"))
        #expect(reasons[2].hasPrefix("Cipher"))
    }

    @Test("An old server that offers AES-CTR, a MAC we know and group 14 can be reached")
    func legacyServerIsCompatible() {
        let server = ServerAlgorithms(
            keyExchange: ["diffie-hellman-group14-sha1", "diffie-hellman-group1-sha1"], hostKeys: ["ssh-rsa", "ssh-dss"],
            ciphers: ["aes128-ctr", "3des-cbc"], macs: ["hmac-sha1", "hmac-md5"]
        )
        #expect(SupportedAlgorithms.incompatibilities(of: server).isEmpty)
    }

    @Test("A CTR-only server whose MACs we cannot use is explained, naming the MACs")
    func noCommonMAC() {
        let server = ServerAlgorithms(
            keyExchange: ["diffie-hellman-group14-sha1"], hostKeys: ["ssh-rsa"], ciphers: ["aes128-ctr"], macs: ["hmac-md5", "umac-64@openssh.com"]
        )
        let reasons = SupportedAlgorithms.incompatibilities(of: server)
        #expect(reasons.count == 1 && reasons[0].hasPrefix("MAC") && reasons[0].contains("hmac-md5"))
    }

    @Test("A server with AES-GCM needs no MAC in common")
    func gcmNeedsNoMAC() {
        let server = ServerAlgorithms(
            keyExchange: ["curve25519-sha256"], hostKeys: ["ssh-ed25519"], ciphers: ["aes256-gcm@openssh.com"], macs: ["hmac-md5"]
        )
        #expect(SupportedAlgorithms.incompatibilities(of: server).isEmpty)
    }
}
