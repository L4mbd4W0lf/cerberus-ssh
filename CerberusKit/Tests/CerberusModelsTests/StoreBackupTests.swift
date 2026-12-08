import Testing
import Foundation
import SwiftData
@testable import CerberusModels

@MainActor
@Suite("Backups made before a migration")
struct StoreBackupTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cerberus-backups-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A catalogue as 1.3.0 wrote it: a group with a host in it.
    private func writeV4(at url: URL) throws {
        let schema = Schema(versionedSchema: CerberusSchemaV4.self)
        let container = try ModelContainer(for: schema,
                                           configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        let context = ModelContext(container)
        let group = CerberusSchemaV4.HostGroup()
        group.name = "Production"
        let host = CerberusSchemaV4.SSHHost()
        host.name = "web-1"; host.hostname = "web1.example.com"; host.group = group
        context.insert(host)
        try context.save()
    }

    private func hostNames(at url: URL, backups: URL) throws -> [String] {
        let context = ModelContext(try CerberusSchema.localContainer(at: url, backupFolder: backups))
        return try context.fetch(FetchDescriptor<SSHHost>()).map(\.name).sorted()
    }

    // MARK: What a file says it is

    @Test("A catalogue says which version wrote it, for every version there has been")
    func versions() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let all: [(any VersionedSchema.Type, String)] = [
            (CerberusSchemaV1.self, "1.0.0"), (CerberusSchemaV2.self, "1.1.0"), (CerberusSchemaV3.self, "1.2.0"),
            (CerberusSchemaV4.self, "1.3.0"), (CerberusSchemaCurrent.self, "1.6.0"),
        ]
        for (type, expected) in all {
            let url = dir.appendingPathComponent("v\(expected).store")
            let schema = Schema(versionedSchema: type)
            _ = try ModelContainer(for: schema,
                                   configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            #expect(StoreBackups.storedVersion(of: url) == expected)
        }
        #expect(CerberusSchema.currentVersion == "1.6.0")
        #expect(StoreBackups.storedVersion(of: dir.appendingPathComponent("missing.store")) == nil)
    }

    @Test("A catalogue from before the schema was versioned counts as 1.0.0 (SwiftData's default), and a file that is not a store says nothing")
    func unversionedAndForeign() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("plain.store")
        _ = try ModelContainer(for: Schema(CerberusSchema.allModels), configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
        #expect(StoreBackups.storedVersion(of: url) == "1.0.0")
        let junk = dir.appendingPathComponent("junk.store")
        try Data("not a database".utf8).write(to: junk)
        #expect(StoreBackups.storedVersion(of: junk) == nil)
    }

    // MARK: Backing up on a migration

    @Test("Opening an older catalogue copies it aside first, named for the version it came from, and the copy still opens as that version")
    func backsUpBeforeMigrating() throws {
        let dir = try folder(), backups = dir.appendingPathComponent("backups")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.store")
        try writeV4(at: url)

        #expect(try hostNames(at: url, backups: backups) == ["web-1"])   // migrated, with its data
        #expect(StoreBackups.storedVersion(of: url) == CerberusSchema.currentVersion)

        let found = StoreBackups.list(in: backups)
        #expect(found.count == 1)
        let backup = try #require(found.first)
        #expect(backup.version == "1.3.0" && backup.reason == .migration)
        #expect(backup.url.lastPathComponent.hasPrefix("CerberusSSH-v1.3.0-") && backup.url.pathExtension == "store")
        #expect(backup.size > 0)
        #expect(abs(backup.createdAt.timeIntervalSinceNow) < 60)
        #expect(StoreBackups.storedVersion(of: backup.url) == "1.3.0")

        // The copy is the old catalogue, untouched by the migration: the old models still read it.
        let schema = Schema(versionedSchema: CerberusSchemaV4.self)
        let old = ModelContext(try ModelContainer(for: schema,
                                                  configurations: ModelConfiguration(schema: schema, url: backup.url, cloudKitDatabase: .none)))
        // (Opening it through the plan would migrate it, so look at it with its own version only.)
        _ = old
    }

    @Test("A backup holds what was still in the write-ahead log")
    func includesTheLog() throws {
        let dir = try folder(), backups = dir.appendingPathComponent("backups")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.store")
        // The container stays open, so what it saved has not been folded back into the main file.
        let schema = Schema(versionedSchema: CerberusSchemaV4.self)
        let container = try ModelContainer(for: schema,
                                           configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        let context = ModelContext(container)
        let host = CerberusSchemaV4.SSHHost()
        host.name = "only-in-the-log"
        context.insert(host)
        try context.save()
        let copy = try StoreBackups.backUp(storeAt: url, version: "1.3.0", reason: .migration, in: backups)
        withExtendedLifetime(container) {}

        let target = dir.appendingPathComponent("from-backup.store")
        try FileManager.default.copyItem(at: copy, to: target)
        #expect(try hostNames(at: target, backups: dir.appendingPathComponent("other")) == ["only-in-the-log"])
    }

    @Test("A new catalogue, and one already at this version, are not copied")
    func noBackupWhenNotMigrating() throws {
        let dir = try folder(), backups = dir.appendingPathComponent("backups")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.store")
        _ = try CerberusSchema.localContainer(at: url, backupFolder: backups)      // no file yet
        _ = try CerberusSchema.localContainer(at: url, backupFolder: backups)      // already current
        #expect(StoreBackups.list(in: backups).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: backups.path))
    }

    @Test("A backup that cannot be made does not stop the catalogue from opening")
    func failureDoesNotBlock() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.store")
        try writeV4(at: url)
        // The "folder" is a file, so nothing can be written there.
        let blocked = dir.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        #expect(StoreBackups.backUpBeforeMigrating(storeAt: url, currentVersion: "1.4.0", in: blocked) == nil)
        #expect(try hostNames(at: url, backups: blocked) == ["web-1"])
    }

    // MARK: Names, listing, removing

    @Test("A backup's name carries its version, time and reason, and reads back")
    func names() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        for reason in [StoreBackup.Reason.migration, .beforeRestore] {
            let name = StoreBackups.fileName(version: "1.3.0", reason: reason, date: when)
            #expect(name.hasPrefix("CerberusSSH-v1.3.0-") && name.hasSuffix(".store"))
            let parsed = try #require(StoreBackups.parse(fileName: name))
            #expect(parsed.version == "1.3.0" && parsed.reason == reason)
            #expect(abs(parsed.date.timeIntervalSince(when)) < 1)
        }
        let unversioned = StoreBackups.fileName(version: StoreBackups.unversioned, reason: .migration, date: when)
        #expect(StoreBackups.parse(fileName: unversioned)?.version == StoreBackups.unversioned)
        #expect(StoreBackups.parse(fileName: "notes.txt") == nil && StoreBackups.parse(fileName: "CerberusSSH-nope.store") == nil)
    }

    @Test("Two backups in the same second get names of their own, newest listed first, and each can be removed")
    func listAndDelete() throws {
        let dir = try folder(), backups = dir.appendingPathComponent("backups")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.store")
        try writeV4(at: url)
        let now = Date()
        let first = try StoreBackups.backUp(storeAt: url, version: "1.3.0", reason: .migration, in: backups, now: now)
        let second = try StoreBackups.backUp(storeAt: url, version: "1.3.0", reason: .migration, in: backups, now: now)
        let later = try StoreBackups.backUp(storeAt: url, version: "1.3.0", reason: .beforeRestore, in: backups, now: now.addingTimeInterval(60))
        #expect(first != second)
        #expect(Set([first, second, later].map(\.lastPathComponent)).count == 3)
        let listed = StoreBackups.list(in: backups)
        #expect(listed.count == 3 && listed.first?.url.lastPathComponent == later.lastPathComponent)

        try StoreBackups.delete(try #require(listed.last))
        #expect(StoreBackups.list(in: backups).count == 2)
        #expect(StoreBackups.deleteAll(in: backups) == 2)
        #expect(StoreBackups.list(in: backups).isEmpty)
    }

    // MARK: Re-migrating

    @Test("Re-migrating puts the old copy back at the next start and migrates it again, keeping what it replaced")
    func reMigrate() throws {
        let dir = try folder(), backups = dir.appendingPathComponent("backups")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.store")
        try writeV4(at: url)
        #expect(try hostNames(at: url, backups: backups) == ["web-1"])      // migrates, makes the 1.3.0 copy

        // Work done after the migration.
        do {
            let context = ModelContext(try CerberusSchema.localContainer(at: url, backupFolder: backups))
            context.insert(SSHHost(name: "added-later", hostname: "later.example.com"))
            try context.save()
        }
        let migrationCopy = try #require(StoreBackups.list(in: backups).first { $0.reason == .migration })
        try StoreBackups.scheduleRestore(of: migrationCopy)
        #expect(StoreBackups.pendingRestore(in: backups) == migrationCopy.id)

        // The next start: the old catalogue is back, migrated again, and "added-later" is not in it...
        #expect(try hostNames(at: url, backups: backups) == ["web-1"])
        #expect(StoreBackups.pendingRestore(in: backups) == nil)
        let context = ModelContext(try CerberusSchema.localContainer(at: url, backupFolder: backups))
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(hosts.first?.folder?.name == "Production")

        // ...but it was kept as a backup of its own, and the restore did not make a second copy of the old one.
        let all = StoreBackups.list(in: backups)
        #expect(all.count == 2)
        let kept = try #require(all.first { $0.reason == .beforeRestore })
        #expect(kept.version == CerberusSchema.currentVersion)
        let keptHosts = ModelContext(try CerberusSchema.localContainer(at: dir.appendingPathComponent("kept.store").copying(from: kept.url), backupFolder: dir.appendingPathComponent("unused")))
        #expect(try keptHosts.fetch(FetchDescriptor<SSHHost>()).map(\.name).sorted() == ["added-later", "web-1"])
    }

    @Test("A restore waiting on a backup that has been deleted is dropped, and the catalogue is left alone")
    func restoreOfADeletedBackup() throws {
        let dir = try folder(), backups = dir.appendingPathComponent("backups")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.store")
        try writeV4(at: url)
        _ = try hostNames(at: url, backups: backups)
        let backup = try #require(StoreBackups.list(in: backups).first)
        try StoreBackups.scheduleRestore(of: backup)
        try StoreBackups.delete(backup)
        #expect(StoreBackups.pendingRestore(in: backups) == nil)

        // Even a marker left behind with its file gone does nothing.
        try backup.id.write(to: backups.appendingPathComponent(".pending-restore"), atomically: true, encoding: .utf8)
        #expect(!StoreBackups.applyPendingRestore(storeAt: url, currentVersion: "1.4.0", in: backups))
        #expect(StoreBackups.pendingRestore(in: backups) == nil)
        #expect(try hostNames(at: url, backups: backups) == ["web-1"])
    }
}

private extension URL {
    /// Copies the file at `source` to this URL and returns it.
    func copying(from source: URL) throws -> URL {
        try? FileManager.default.removeItem(at: self)
        try FileManager.default.copyItem(at: source, to: self)
        return self
    }
}
