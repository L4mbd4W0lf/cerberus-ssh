import Foundation
import Testing
@testable import CerberusVault

@Suite("Scanning an OpenSSH folder")
struct SSHDirectoryScanTests {
    private func folder(_ files: [String: String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in files { try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        return dir
    }

    @Test func findsKeysAndKnownHostsAndIgnoresTheRest() throws {
        let dir = try folder([
            "id_ed25519": KeyFixtures.ed25519Private,
            "id_ed25519.pub": KeyFixtures.ed25519Public,
            "id_ecdsa": KeyFixtures.ecdsaP256Private,
            "known_hosts": "example.com ssh-ed25519 AAAA\n",
            "config": "Host *\n  User me\n",
            "authorized_keys": KeyFixtures.ed25519Public,
            "notes.txt": "-----BEGIN nothing-----",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let scan = SSHDirectoryScan.scan(dir)

        #expect(scan.keys.map(\.fileName) == ["id_ecdsa", "id_ed25519"])
        #expect(scan.keys.first { $0.fileName == "id_ed25519" }?.publicKeyURL != nil)
        #expect(scan.keys.first { $0.fileName == "id_ecdsa" }?.publicKeyURL == nil)
        #expect(scan.keys.allSatisfy { !$0.isEncrypted })
        #expect(scan.keys.first { $0.fileName == "id_ed25519" }?.algorithm == "ssh-ed25519")
        #expect(scan.knownHostsURL?.lastPathComponent == "known_hosts")
        #expect(!scan.isEmpty)
    }

    @Test func anEmptyOrMissingFolderIsEmpty() throws {
        let dir = try folder(["known_hosts": ""])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(SSHDirectoryScan.scan(dir).isEmpty)
        #expect(SSHDirectoryScan.scan(dir.appendingPathComponent("nope")).isEmpty)
    }

    @Test func aHugeFileIsNotTreatedAsAKey() throws {
        let big = "-----BEGIN RSA PRIVATE KEY-----\n" + String(repeating: "A", count: 70_000) + "\n-----END RSA PRIVATE KEY-----"
        let dir = try folder(["big": big])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(SSHDirectoryScan.scan(dir).keys.isEmpty)
    }
}
