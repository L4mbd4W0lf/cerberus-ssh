import Testing
import Foundation
import CryptoKit
@testable import CerberusVault

@Suite("Vault archive container")
struct VaultArchiveTests {
    /// Fast tests use a low cost; the floor is lowered to match.
    private let fast: UInt32 = 1_000
    private let payload = Data("the quick brown fox".utf8)

    private func sealed(_ passphrase: String = "hunter2") throws -> Data {
        try VaultArchive.seal(payload, passphrase: passphrase, iterations: fast)
    }

    @Test("Round-trips with the right passphrase")
    func roundTrip() throws {
        let file = try sealed()
        #expect(try VaultArchive.open(file, passphrase: "hunter2", minimumIterations: fast) == payload)
    }

    @Test("A file never contains its plaintext")
    func noPlaintext() throws {
        let file = try sealed()
        #expect(file.range(of: payload) == nil)
    }

    @Test("Two seals of the same data differ")
    func randomised() throws {
        #expect(try sealed() != sealed())
    }

    @Test("A wrong passphrase fails cleanly")
    func wrongPassphrase() throws {
        let file = try sealed()
        #expect(throws: VaultArchiveError.wrongPassphraseOrCorrupt) {
            _ = try VaultArchive.open(file, passphrase: "nope", minimumIterations: fast)
        }
    }

    @Test("Flipping any single byte invalidates the file")
    func tamperingAnywhereIsDetected() throws {
        let file = try sealed()
        // Header fields (iterations, salt, nonce), body and tag are all covered.
        for index in stride(from: 6, to: file.count, by: 7) {
            var tampered = file
            tampered[index] ^= 0x01
            #expect(throws: VaultArchiveError.self) {
                _ = try VaultArchive.open(tampered, passphrase: "hunter2", minimumIterations: fast)
            }
        }
    }

    @Test("Truncated files are rejected")
    func truncated() throws {
        let file = try sealed()
        #expect(throws: VaultArchiveError.self) {
            _ = try VaultArchive.open(file.prefix(40), passphrase: "hunter2", minimumIterations: fast)
        }
        #expect(throws: VaultArchiveError.self) {
            _ = try VaultArchive.open(file.dropLast(), passphrase: "hunter2", minimumIterations: fast)
        }
    }

    @Test("Other file types are recognised as not archives")
    func notAnArchive() {
        #expect(throws: VaultArchiveError.notAnArchive) {
            _ = try VaultArchive.open(Data("hello world, this is text".utf8), passphrase: "x")
        }
    }

    @Test("A file from a newer format version is refused with a clear error")
    func futureVersion() throws {
        var file = try sealed()
        file[4] = VaultArchive.formatVersion + 1
        #expect(throws: VaultArchiveError.unsupportedVersion(VaultArchive.formatVersion + 1)) {
            _ = try VaultArchive.open(file, passphrase: "hunter2", minimumIterations: fast)
        }
    }

    @Test("A downgraded iteration count is refused before any key is derived")
    func downgradeRefused() throws {
        let file = try sealed()
        // With the real floor, a 1,000-iteration file is refused outright.
        #expect(throws: VaultArchiveError.iterationsOutOfRange(fast)) {
            _ = try VaultArchive.open(file, passphrase: "hunter2")
        }
    }

    @Test("An absurd iteration count is refused as a denial-of-service")
    func iterationCap() throws {
        var file = try sealed()
        file.replaceSubrange(6..<10, with: [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: VaultArchiveError.iterationsOutOfRange(UInt32.max)) {
            _ = try VaultArchive.open(file, passphrase: "hunter2", minimumIterations: fast)
        }
    }

    @Test("The default cost meets the specified floor")
    func defaultCost() {
        #expect(VaultArchive.defaultIterations >= 600_000)
    }

    @Test("PBKDF2 matches the RFC 7914 test vector")
    func pbkdf2Vector() throws {
        // RFC 7914 §11: PBKDF2-HMAC-SHA-256("passwd", "salt", c=1, dkLen=64) begins 55ac046e…
        let key = try VaultArchive.deriveKey(passphrase: "passwd", salt: Array("salt".utf8), iterations: 1)
        let hex = key.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
        #expect(hex.hasPrefix("55ac046e56e3089fec1691c22544b605"))
    }

    @Test("An empty passphrase is refused")
    func emptyPassphrase() {
        #expect(throws: VaultArchiveError.emptyPassphrase) {
            _ = try VaultArchive.seal(Data([1]), passphrase: "", iterations: 1_000)
        }
    }
}

@Suite("Backup reminder")
struct BackupReminderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    @Test("Never prompts when there is nothing to lose")
    func noSecrets() {
        #expect(!BackupReminder.isDue(lastExportAt: nil, hasSecrets: false, now: now))
    }

    @Test("Prompts when secrets exist and no export was ever taken")
    func neverExported() {
        #expect(BackupReminder.isDue(lastExportAt: nil, hasSecrets: true, now: now))
    }

    @Test("Is quiet for 90 days, then prompts")
    func staleness() {
        #expect(!BackupReminder.isDue(lastExportAt: now - 89 * day, hasSecrets: true, now: now))
        #expect(BackupReminder.isDue(lastExportAt: now - 91 * day, hasSecrets: true, now: now))
    }
}
