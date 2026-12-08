import Foundation
import SwiftData
import CoreData
import SQLite3

/// A copy of the catalogue file kept beside it, so a migration that goes wrong (or a version that turns out to be
/// unwanted) can be undone. Made when the app opens a catalogue written by an older version, before the
/// migration changes it, and named after the version it came from.
public struct StoreBackup: Identifiable, Equatable, Sendable {
    public enum Reason: String, Sendable {
        /// Taken just before the store was migrated to a newer version.
        case migration
        /// The catalogue that was replaced when an earlier backup was restored.
        case beforeRestore
    }

    public let url: URL
    /// The schema version the catalogue was at, as `1.3.0`; ``StoreBackups/unversioned`` for one made before the
    /// schema was versioned.
    public let version: String
    public let createdAt: Date
    public let reason: Reason
    public let size: Int64

    public var id: String { url.lastPathComponent }
}

/// Backups of the catalogue made before a migration, and how they are listed, restored and removed (see
/// ``StoreBackup``). Nothing here opens the catalogue as SwiftData: a file is read with SQLite and Core Data
/// metadata only, so it works on a store the current models could not open.
public enum StoreBackups {
    /// What a catalogue is called when its file records no version (written before the schema was versioned).
    public static let unversioned = "unversioned"

    private static let prefix = "CerberusSSH-"
    private static let suffix = ".store"
    private static let beforeRestoreTag = "-before-restore"
    private static let pendingName = ".pending-restore"

    /// Where the backups of the catalogue at `storeURL` are kept: a folder of their own beside it.
    public static func folder(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("Migration Backups", isDirectory: true)
    }

    /// Where the app keeps them.
    public static var folder: URL { folder(for: CerberusSchema.storeURL) }

    // MARK: Versions

    /// The schema version a catalogue file says it was written with, `unversioned` when it says none, nil when the
    /// file is missing or not a store this can read.
    public static func storedVersion(of url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // Read from a copy with its write-ahead log beside it, as `looksLikeOurs` does: recent changes may only be in
        // the log, and reading the real one could checkpoint it, which is not for a look to do.
        guard let copy = try? copyOfFiles(of: url) else { return nil }
        defer { try? FileManager.default.removeItem(at: copy.folder) }
        guard let metadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: copy.store) else {
            return nil
        }
        let identifiers = (metadata[NSStoreModelVersionIdentifiersKey] as? [String]) ?? []
        return identifiers.first(where: { !$0.isEmpty }) ?? unversioned
    }

    // MARK: Making a backup

    /// Backs the catalogue at `storeURL` up before it is migrated, if it is at a version other than `currentVersion`.
    /// A missing file, a new store, or one already current needs none. A failure is logged and not thrown: not being
    /// able to take the copy must not stop the app from opening.
    @discardableResult
    public static func backUpBeforeMigrating(
        storeAt storeURL: URL, currentVersion: String, in folder: URL, now: Date = Date()
    ) -> URL? {
        guard let version = storedVersion(of: storeURL), version != currentVersion else { return nil }
        do {
            let backup = try backUp(storeAt: storeURL, version: version, reason: .migration, in: folder, now: now)
            CerberusLog.info("store", "backed the catalogue up before migrating it from \(version) to \(currentVersion): \(backup.lastPathComponent)")
            return backup
        } catch {
            CerberusLog.error("store", "could not back the catalogue up before migrating it from \(version); opening it anyway", error)
            return nil
        }
    }

    /// Writes one self-contained file holding what the catalogue at `storeURL` holds now, with the version in its name.
    public static func backUp(
        storeAt storeURL: URL, version: String, reason: StoreBackup.Reason, in folder: URL, now: Date = Date()
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = fileName(version: version, reason: reason, date: now)
        var destination = folder.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: destination.path) {
            destination = folder.appendingPathComponent(name.replacingOccurrences(of: suffix, with: "-\(n)\(suffix)"))
            n += 1
        }

        // SQLite's online backup, from a copy of the store and its log: one consistent file, with whatever was still
        // in the write-ahead log, and the live files untouched.
        let copy = try copyOfFiles(of: storeURL)
        defer { try? fm.removeItem(at: copy.folder) }
        let partial = destination.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        try sqliteBackup(from: copy.store, to: partial)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
        try fm.moveItem(at: partial, to: destination)
        return destination
    }

    private static func sqliteBackup(from source: URL, to destination: URL) throws {
        var from: OpaquePointer?, to: OpaquePointer?
        defer { sqlite3_close(from); sqlite3_close(to) }
        guard sqlite3_open_v2(source.path, &from, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw BackupError.sqlite("open the catalogue") }
        guard sqlite3_open_v2(destination.path, &to, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { throw BackupError.sqlite("create the backup") }
        guard let job = sqlite3_backup_init(to, "main", from, "main") else { throw BackupError.sqlite("start the backup") }
        let step = sqlite3_backup_step(job, -1)
        let finish = sqlite3_backup_finish(job)
        guard step == SQLITE_DONE, finish == SQLITE_OK else { throw BackupError.sqlite("write the backup") }
    }

    private struct FileCopy { let folder: URL; let store: URL }

    /// The store, its log and its shared memory, copied into a folder of their own.
    private static func copyOfFiles(of url: URL) throws -> FileCopy {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("cerberus-store-copy-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: url.path + suffix) {
                try fm.copyItem(atPath: url.path + suffix, toPath: folder.appendingPathComponent("copy.store" + suffix).path)
            }
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        return FileCopy(folder: folder, store: folder.appendingPathComponent("copy.store"))
    }

    public enum BackupError: Error, CustomStringConvertible {
        case sqlite(String)
        case missing
        public var description: String {
            switch self {
            case .sqlite(let step): "SQLite could not \(step)."
            case .missing: "That backup is no longer there."
            }
        }
    }

    // MARK: Names

    /// The name a backup of a catalogue at `version`, taken at `date`, is given.
    public static func fileName(version: String, reason: StoreBackup.Reason, date: Date) -> String {
        let stamp = timestamp.string(from: date)
        return prefix + "v\(version)-" + stamp + (reason == .beforeRestore ? beforeRestoreTag : "") + suffix
    }

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// What a backup's name says: its version, when it was taken and why. Nil for a file that is not one.
    static func parse(fileName name: String) -> (version: String, date: Date, reason: StoreBackup.Reason)? {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
        var body = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        // A name made unique by a counter ends "-2", "-3".
        if let range = body.range(of: #"-\d{1,3}$"#, options: .regularExpression) { body = String(body[..<range.lowerBound]) }
        var reason = StoreBackup.Reason.migration
        if body.hasSuffix(beforeRestoreTag) { reason = .beforeRestore; body = String(body.dropLast(beforeRestoreTag.count)) }
        // `v<version>-<yyyyMMdd>-<HHmmss>`; the version has no dashes.
        let parts = body.split(separator: "-").map(String.init)
        guard parts.count == 3, parts[0].hasPrefix("v"), let date = timestamp.date(from: parts[1] + "-" + parts[2]) else { return nil }
        return (String(parts[0].dropFirst()), date, reason)
    }

    // MARK: Listing and removing

    /// The backups in `folder`, newest first.
    public static func list(in folder: URL) -> [StoreBackup] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.compactMap { name -> StoreBackup? in
            guard let parsed = parse(fileName: name) else { return nil }
            let url = folder.appendingPathComponent(name)
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            return StoreBackup(url: url, version: parsed.version, createdAt: parsed.date, reason: parsed.reason, size: size)
        }
        .sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
    }

    public static func delete(_ backup: StoreBackup) throws {
        try FileManager.default.removeItem(at: backup.url)
        // A restore waiting on this backup has nothing to restore from.
        let pending = backup.url.deletingLastPathComponent().appendingPathComponent(pendingName)
        if (try? String(contentsOf: pending, encoding: .utf8)) == backup.id { try? FileManager.default.removeItem(at: pending) }
    }

    /// Removes every backup in `folder`, and any restore waiting on one. Returns how many went.
    @discardableResult
    public static func deleteAll(in folder: URL) -> Int {
        let backups = list(in: folder)
        for backup in backups { try? FileManager.default.removeItem(at: backup.url) }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(pendingName))
        return backups.count
    }

    // MARK: Restoring

    /// The backup the next launch will restore, if one is waiting.
    public static func pendingRestore(in folder: URL) -> String? {
        let name = try? String(contentsOf: folder.appendingPathComponent(pendingName), encoding: .utf8)
        return name.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Asks for `backup` to be put back as the catalogue the next time the app starts (the running app has the
    /// catalogue open, so it cannot be swapped under it). The restored catalogue is migrated again from its own
    /// version as it opens.
    public static func scheduleRestore(of backup: StoreBackup) throws {
        guard FileManager.default.fileExists(atPath: backup.url.path) else { throw BackupError.missing }
        let marker = backup.url.deletingLastPathComponent().appendingPathComponent(pendingName)
        try backup.id.write(to: marker, atomically: true, encoding: .utf8)
    }

    public static func cancelRestore(in folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(pendingName))
    }

    /// Carries out a waiting restore, before the catalogue is opened: what is there now is kept as a backup of its
    /// own, then the chosen backup takes its place. Returns whether it restored. A restore that cannot be done is
    /// dropped and the catalogue left as it was.
    @discardableResult
    public static func applyPendingRestore(
        storeAt storeURL: URL, currentVersion: String, in folder: URL, now: Date = Date()
    ) -> Bool {
        guard let name = pendingRestore(in: folder) else { return false }
        cancelRestore(in: folder)
        let fm = FileManager.default
        let source = folder.appendingPathComponent(name)
        guard fm.fileExists(atPath: source.path), parse(fileName: name) != nil else {
            CerberusLog.error("store", "the backup to restore, \(name), is not there; the catalogue was left as it was")
            return false
        }
        do {
            // What is being replaced is kept, so a restore never loses what came after the backup.
            if fm.fileExists(atPath: storeURL.path) {
                let version = storedVersion(of: storeURL) ?? currentVersion
                _ = try backUp(storeAt: storeURL, version: version, reason: .beforeRestore, in: folder, now: now)
            }
            // Written beside the store and moved in, then the old log removed: a log from the old file must not meet the new one.
            let staged = storeURL.appendingPathExtension("restoring")
            try? fm.removeItem(at: staged)
            try fm.copyItem(at: source, to: staged)
            for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: storeURL.path + suffix) }
            try fm.moveItem(at: staged, to: storeURL)
            CerberusLog.info("store", "restored the catalogue from \(name); it is migrated again as it opens")
            return true
        } catch {
            CerberusLog.error("store", "could not restore the catalogue from \(name); it was left as it was", error)
            return false
        }
    }
}
