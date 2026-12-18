import Foundation
import SwiftData
import SQLite3

/// The catalogue as it is at one moment, for a run that only reads it while the app may have it open and be
/// writing to it: an automatic backup made with the app closed (or not) by the background agent.
///
/// Nothing here writes to the catalogue. Unlike ``CerberusSchema/localContainer(inMemory:at:backupFolder:)``, it
/// never migrates, never moves a catalogue from the old shared place, never makes a copy before a migration and
/// never carries out a restore that is waiting: those are for the app to do as it opens. The catalogue is read
/// through a read-only SQLite connection, with SQLite's online backup, into a private folder of its own: one
/// consistent picture, with whatever was still in the write-ahead log, even while the app writes. That picture
/// is opened only if it is at exactly the version these models are, and is removed when this is closed.
public final class ReadOnlyCatalogue {
    public enum OpenError: Error, CustomStringConvertible, Equatable {
        /// There is no catalogue yet.
        case missing
        /// The catalogue is at another version than these models: the app has not opened it since an update (so
        /// it is not migrated yet), or it was written by a newer one. Either way it is for the app to open.
        case notCurrent(stored: String?, app: String)
        /// SQLite could not read it.
        case sqlite(String)

        public var description: String {
            switch self {
            case .missing:
                "There is no catalogue to back up yet."
            case .notCurrent(let stored, let app):
                "The catalogue is at version \(stored ?? "unknown") and this is \(app). Open CerberusSSH once so it can bring the catalogue up to date; backups run again after that."
            case .sqlite(let step):
                "SQLite could not \(step)."
            }
        }
    }

    public let container: ModelContainer
    let folder: URL
    private var isClosed = false

    /// Opens a picture of the catalogue at `storeURL` (the app's own by default).
    public init(storeURL: URL = CerberusSchema.storeURL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: storeURL.path) else { throw OpenError.missing }

        let folder = fm.temporaryDirectory.appendingPathComponent("cerberus-read-only-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let snapshot = folder.appendingPathComponent("catalogue.store")
            try Self.snapshot(of: storeURL, to: snapshot)
            let stored = StoreBackups.storedVersion(of: snapshot)
            guard stored == CerberusSchema.currentVersion else {
                throw OpenError.notCurrent(stored: stored, app: CerberusSchema.currentVersion)
            }
            let schema = Schema(versionedSchema: CerberusSchemaCurrent.self)
            container = try ModelContainer(
                for: schema,
                configurations: ModelConfiguration(schema: schema, url: snapshot, allowsSave: false, cloudKitDatabase: .none)
            )
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        self.folder = folder
    }

    /// Removes the picture. Done by itself when this goes away; closing sooner keeps it on disk for less time.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        try? FileManager.default.removeItem(at: folder)
    }

    deinit { close() }

    /// SQLite's online backup of the live catalogue, read through a read-only connection: it takes a read
    /// transaction, so the copy is of one moment, and the live files are not written.
    /// How long a read waits, at most, for the catalogue to stop being busy.
    static let busyLimit: TimeInterval = 15

    static func snapshot(of source: URL, to destination: URL) throws {
        var from: OpaquePointer?, to: OpaquePointer?
        defer { sqlite3_close(from); sqlite3_close(to) }
        guard sqlite3_open_v2(source.path, &from, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw OpenError.sqlite("open the catalogue to read it")
        }
        guard sqlite3_open_v2(destination.path, &to, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw OpenError.sqlite("create the copy to read")
        }
        // The app may be writing, or checkpointing its log as it closes the catalogue: wait for that, a while.
        sqlite3_busy_timeout(from, 2_000)
        guard let job = sqlite3_backup_init(to, "main", from, "main") else { throw OpenError.sqlite("start reading the catalogue") }
        var step = sqlite3_backup_step(job, -1)
        let deadline = Date().addingTimeInterval(busyLimit)
        while step == SQLITE_BUSY || step == SQLITE_LOCKED, Date() < deadline {
            usleep(50_000)
            step = sqlite3_backup_step(job, -1)
        }
        let finish = sqlite3_backup_finish(job)
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            throw OpenError.sqlite(step == SQLITE_BUSY || step == SQLITE_LOCKED ? "read the catalogue: it stayed busy" : "read the catalogue")
        }
        // The copy came over in write-ahead-log mode, which a read-only store cannot open; it needs no log.
        guard sqlite3_exec(to, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK else {
            throw OpenError.sqlite("prepare the copy to read")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }
}
