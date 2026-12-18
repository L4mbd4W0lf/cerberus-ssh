import Foundation
import Testing
import SwiftData
import CerberusModels
@testable import CerberusVault

@MainActor
@Suite("An automatic backup, as the app and the background agent make it")
struct AutoBackupRunTests {
    private let root: URL
    private let folder: URL
    private let suite: String
    private let defaults: UserDefaults
    private let passphrases = InMemoryExportPassphraseStore("correct horse battery")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("auto-backup-run-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = "cerberus-auto-backup-run-\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: AutoBackupSettings.enabledKey)
        defaults.set(folder.path, forKey: AutoBackupSettings.folderKey)
        defaults.set("weekly", forKey: AutoBackupSettings.frequencyKey)
        defaults.set(3, forKey: AutoBackupSettings.keepKey)
    }

    private var pending: PendingBackups { PendingBackups(folder: root.appendingPathComponent("PendingBackups", isDirectory: true)) }
    private var lock: BackupLock { BackupLock(url: root.appendingPathComponent("backup.lock")) }

    private var run: AutoBackupRun {
        var run = AutoBackupRun(settings: AutoBackupSettings(defaults: defaults), pending: pending, lock: lock, passphrases: passphrases)
        run.iterations = 1_000
        return run
    }

    private func catalogue() throws -> ModelContext {
        let context = ModelContext(try CerberusSchema.localContainer(inMemory: true))
        context.insert(SSHHost(name: "web-1", hostname: "web1.example.test"))
        try context.save()
        return context
    }

    private func vault() async throws -> Vault {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        return vault
    }

    private func backups(in url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter(BackupSchedule.isAutomaticBackup).sorted()
    }

    /// Fails the test if the catalogue is asked for.
    private func noCatalogue() throws -> ModelContext {
        Issue.record("the catalogue was opened when no backup was to be taken")
        return try catalogue()
    }

    @Test func nothingHappensWhileItIsOff() async throws {
        defaults.set(false, forKey: AutoBackupSettings.enabledKey)
        #expect(await run.run(now: now, catalogue: noCatalogue, vault: try vault(), themes: []) == .off)
    }

    @Test func nothingIsTakenBeforeItIsDue() async throws {
        defaults.set(now.addingTimeInterval(-3600).timeIntervalSince1970, forKey: AutoBackupSettings.lastAtKey)
        #expect(!run.hasWork(now: now))
        #expect(await run.run(now: now, catalogue: noCatalogue, vault: try vault(), themes: []) == .nothingToDo)
        #expect(backups(in: folder).isEmpty)
    }

    @Test func aDueBackupIsWrittenToTheFolderAndRecorded() async throws {
        defaults.set("an old failure", forKey: AutoBackupSettings.lastErrorKey)
        let outcome = await run.run(now: now, catalogue: catalogue, vault: try vault(), themes: [])
        let name = BackupSchedule.fileName(for: now)
        guard case .finished(let report) = outcome else { Issue.record("not finished: \(outcome)"); return }
        #expect(report.taken == name && !report.keptOnThisMac && report.hosts == 1)
        #expect(backups(in: folder) == [name])
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)[.posixPermissions] as? Int
        #expect(mode == 0o600, "the backup is readable by other users")
        let data = try Data(contentsOf: folder.appendingPathComponent(name))
        #expect(!String(decoding: data, as: UTF8.self).contains("web1.example.test"), "the backup is not sealed")
        #expect(AutoBackupSettings(defaults: defaults).lastBackupAt == now)
        #expect(defaults.string(forKey: AutoBackupSettings.lastFileKey) == name)
        #expect(defaults.string(forKey: AutoBackupSettings.lastErrorKey) == nil)
    }

    @Test func aBackupForAFolderThatIsAwayIsKeptHereAndCountsAsTaken() async throws {
        try FileManager.default.removeItem(at: folder)
        let outcome = await run.run(now: now, catalogue: catalogue, vault: try vault(), themes: [])
        guard case .finished(let report) = outcome else { Issue.record("not finished: \(outcome)"); return }
        #expect(report.keptOnThisMac)
        #expect(pending.names() == [BackupSchedule.fileName(for: now)])
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the missing folder was made")
        #expect(AutoBackupSettings(defaults: defaults).lastBackupAt == now)
    }

    @Test func oneKeptHereIsMovedOnceTheFolderIsBackWithoutTakingAnother() async throws {
        try FileManager.default.removeItem(at: folder)
        _ = await run.run(now: now, catalogue: catalogue, vault: try vault(), themes: [])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let later = now.addingTimeInterval(3600)   // not due again yet
        #expect(run.hasWork(now: later))
        let outcome = await run.run(now: later, catalogue: noCatalogue, vault: try vault(), themes: [])
        guard case .finished(let report) = outcome else { Issue.record("not finished: \(outcome)"); return }
        #expect(report.moved == [BackupSchedule.fileName(for: now)] && report.taken == nil)
        #expect(backups(in: folder) == [BackupSchedule.fileName(for: now)])
        #expect(pending.count == 0)
    }

    @Test func onlyTheLastFewAreKept() async throws {
        let vault = try await vault()
        for day in 0..<5 {
            _ = await run.run(force: true, now: now.addingTimeInterval(Double(day) * 86_400), catalogue: catalogue, vault: vault, themes: [])
        }
        #expect(backups(in: folder) == (2..<5).map { BackupSchedule.fileName(for: now.addingTimeInterval(Double($0) * 86_400)) })
    }

    @Test func withNoPassphraseItFailsBeforeReadingTheCatalogue() async throws {
        try passphrases.forget()
        let outcome = await run.run(now: now, catalogue: noCatalogue, vault: try vault(), themes: [])
        #expect(outcome == .failed(AutoBackupError.noPassphrase.errorDescription!))
        #expect(defaults.string(forKey: AutoBackupSettings.lastErrorKey) == AutoBackupError.noPassphrase.errorDescription)
        #expect(backups(in: folder).isEmpty)
    }

    @Test func aCatalogueThatCannotBeReadIsReportedWithItsReason() async throws {
        let reason = ReadOnlyCatalogue.OpenError.notCurrent(stored: "1.7.0", app: CerberusSchema.currentVersion)
        let outcome = await run.run(now: now, catalogue: { throw reason }, vault: try vault(), themes: [])
        #expect(outcome == .failed(reason.description))
        #expect(defaults.string(forKey: AutoBackupSettings.lastErrorKey) == reason.description)
        #expect(AutoBackupSettings(defaults: defaults).lastBackupAt == nil, "a backup that was not taken counts as taken")
    }

    @Test func whileAnotherRunIsMakingOneThisOneLeavesItToThatRun() async throws {
        let held = try #require(try lock.acquire())
        defer { held.release() }
        #expect(await run.run(now: now, catalogue: noCatalogue, vault: try vault(), themes: []) == .busy)
        #expect(backups(in: folder).isEmpty)
    }

    @Test func itReadsACatalogueItCannotWriteTo() async throws {
        let store = root.appendingPathComponent("CerberusSSH.store")
        do {
            let context = ModelContext(try CerberusSchema.localContainer(at: store, backupFolder: root.appendingPathComponent("Migration Backups")))
            context.insert(SSHHost(name: "db-1", hostname: "db1.example.test"))
            try context.save()
        }
        var opened: ReadOnlyCatalogue?
        let outcome = await run.run(now: now, catalogue: {
            let catalogue = try ReadOnlyCatalogue(storeURL: store)
            opened = catalogue
            return ModelContext(catalogue.container)
        }, vault: try vault(), themes: [])
        opened?.close()
        guard case .finished(let report) = outcome else { Issue.record("not finished: \(outcome)"); return }
        #expect(report.hosts == 1)
        #expect(backups(in: folder).count == 1)
    }
}
