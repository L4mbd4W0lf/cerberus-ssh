import Foundation
import Testing
@testable import CerberusVault

@Suite("Backups waiting for their folder")
struct PendingBackupsTests {
    private let root: URL
    private let pending: PendingBackups
    private let destination: URL
    private let fm = FileManager.default

    init() throws {
        root = fm.temporaryDirectory.appendingPathComponent("pending-backups-\(UUID().uuidString)", isDirectory: true)
        pending = PendingBackups(folder: root.appendingPathComponent("PendingBackups", isDirectory: true))
        destination = root.appendingPathComponent("share", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    }

    /// A real sealed archive, cheap to make: the header check needs the real format.
    private func sealed(_ text: String) throws -> Data {
        try VaultArchive.seal(Data(text.utf8), passphrase: "test passphrase", iterations: 1_000)
    }

    private func name(_ day: Int) -> String {
        BackupSchedule.fileName(for: Date(timeIntervalSince1970: 1_800_000_000 + Double(day) * 86_400))
    }

    private func contents(of folder: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    @Test func nothingIsWaitingAtFirstAndDeliveringIsANoOp() throws {
        #expect(pending.count == 0)
        #expect(try pending.deliver(to: destination).isEmpty)
        #expect(!fm.fileExists(atPath: pending.folder.path), "the folder was made with nothing to put in it")
    }

    @Test func onlyTheNewestIsKept() throws {
        try pending.hold(try sealed("first"), named: name(1))
        try pending.hold(try sealed("second"), named: name(2))
        #expect(pending.names() == [name(2)])
    }

    @Test func itIsKeptPrivately() throws {
        try pending.hold(try sealed("first"), named: name(1))
        let folderMode = try fm.attributesOfItem(atPath: pending.folder.path)[.posixPermissions] as? Int
        let fileMode = try fm.attributesOfItem(atPath: pending.folder.appendingPathComponent(name(1)).path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700)
        #expect(fileMode == 0o600)
    }

    @Test func deliveringMovesItAcrossIntact() throws {
        let data = try sealed("snapshot")
        try pending.hold(data, named: name(1))
        #expect(try pending.deliver(to: destination) == [name(1)])
        #expect(pending.count == 0)
        #expect(contents(of: destination) == [name(1)])
        #expect(try Data(contentsOf: destination.appendingPathComponent(name(1))) == data)
        let mode = try fm.attributesOfItem(atPath: destination.appendingPathComponent(name(1)).path)[.posixPermissions] as? Int
        #expect(mode == 0o600, "the backup moved across is readable by other users")
    }

    @Test func aFolderThatIsGoneAgainKeepsItHere() throws {
        try pending.hold(try sealed("snapshot"), named: name(1))
        try fm.removeItem(at: destination)
        #expect(throws: (any Error).self) { try pending.deliver(to: destination) }
        #expect(pending.names() == [name(1)], "the backup waiting was lost when the move failed")
    }

    @Test func aMoveCutOffHalfwayIsClearedUpAndDoneAgain() throws {
        let data = try sealed("snapshot")
        try pending.hold(data, named: name(1))
        // What a copy cut off by the share going away leaves behind.
        let partial = PendingBackups.partialName(for: name(1))
        try data.prefix(10).write(to: destination.appendingPathComponent(partial))
        #expect(!BackupSchedule.isAutomaticBackup(partial), "an unfinished copy would be taken for a backup, and pruned as one")
        #expect(BackupSchedule.namesToDelete(among: [partial, name(0), name(1)], keep: 1) == [name(0)])

        #expect(try pending.deliver(to: destination) == [name(1)])
        #expect(contents(of: destination) == [name(1)], "the unfinished copy was left in the folder")
        #expect(try Data(contentsOf: destination.appendingPathComponent(name(1))) == data)
    }

    @Test func oneAlreadyThereFromAMoveThatStoppedIsNotCopiedTwice() throws {
        let data = try sealed("snapshot")
        try pending.hold(data, named: name(1))
        try data.write(to: destination.appendingPathComponent(name(1)))
        #expect(try pending.deliver(to: destination) == [name(1)])
        #expect(pending.count == 0)
        #expect(contents(of: destination) == [name(1)])
    }

    @Test func aDifferentFileUnderTheSameNameIsReplaced() throws {
        let data = try sealed("snapshot")
        try pending.hold(data, named: name(1))
        try Data("truncated".utf8).write(to: destination.appendingPathComponent(name(1)))
        #expect(try pending.deliver(to: destination) == [name(1)])
        #expect(try Data(contentsOf: destination.appendingPathComponent(name(1))) == data)
        #expect(contents(of: destination) == [name(1)])
    }

    @Test func somethingThatIsNotABackupIsDroppedNotDelivered() throws {
        try fm.createDirectory(at: pending.folder, withIntermediateDirectories: true)
        try Data("not a backup".utf8).write(to: pending.folder.appendingPathComponent(name(1)))
        #expect(try pending.deliver(to: destination).isEmpty)
        #expect(pending.count == 0)
        #expect(contents(of: destination).isEmpty)
    }

    @Test func otherFilesInEitherFolderAreLeftAlone() throws {
        try pending.hold(try sealed("snapshot"), named: name(1))
        try Data("mine".utf8).write(to: destination.appendingPathComponent(".hidden-notes"))
        try Data("mine".utf8).write(to: destination.appendingPathComponent("my-own-export.cerberusvault"))
        try pending.deliver(to: destination)
        #expect(contents(of: destination) == [".hidden-notes", "my-own-export.cerberusvault", name(1)].sorted())
    }

    @Test func removingAllTakesTheFolder() throws {
        try pending.hold(try sealed("snapshot"), named: name(1))
        pending.removeAll()
        #expect(!fm.fileExists(atPath: pending.folder.path))
    }
}
