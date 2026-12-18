import Foundation
import Testing
@testable import CerberusVault

@Suite("One automatic backup at a time")
struct BackupLockTests {
    private let lock = BackupLock(url: FileManager.default.temporaryDirectory
        .appendingPathComponent("backup-lock-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("backup.lock"))

    @Test func whileOneRunHoldsItAnotherDoesNotGetIt() throws {
        let first = try #require(try lock.acquire())
        #expect(try lock.acquire() == nil, "a second run got the lock while the first held it")
        first.release()
        #expect(try lock.acquire() != nil, "the lock was not free once released")
    }

    @Test func itIsFreedWhenTheHolderGoesAway() throws {
        var held = try lock.acquire()
        #expect(held != nil)
        held = nil
        #expect(try lock.acquire() != nil, "a holder that went away kept the lock")
    }

    @Test func releasingTwiceIsHarmless() throws {
        let held = try #require(try lock.acquire())
        held.release()
        held.release()
        let again = try #require(try lock.acquire())
        #expect(try lock.acquire() == nil)
        again.release()
    }

    @Test func theLockFileIsPrivate() throws {
        let held = try #require(try lock.acquire())
        defer { held.release() }
        let mode = try FileManager.default.attributesOfItem(atPath: lock.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}
