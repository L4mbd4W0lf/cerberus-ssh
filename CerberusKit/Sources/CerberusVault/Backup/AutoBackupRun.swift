import Foundation
import SwiftData
import CerberusModels

/// Where automatic backups are configured. Kept in the user defaults rather than in the catalogue on purpose: a
/// folder and a schedule belong to this Mac, and must not travel to another one with the hosts.
public struct AutoBackupSettings {
    public static let enabledKey = "autoBackupEnabled"
    public static let folderKey = "autoBackupFolder"
    public static let frequencyKey = "autoBackupFrequency"
    public static let keepKey = "autoBackupKeep"
    public static let lastAtKey = "autoBackupLastAt"
    public static let lastErrorKey = "autoBackupLastError"
    public static let lastFileKey = "autoBackupLastFile"

    public let defaults: UserDefaults

    /// The app's own preferences by default. The background run is the app's own program started from its bundle,
    /// so `.standard` is the app's domain there too.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    public var folderURL: URL? {
        defaults.string(forKey: Self.folderKey).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }
    public var frequency: BackupFrequency { BackupFrequency(stored: defaults.string(forKey: Self.frequencyKey) ?? "") }
    public var keep: Int {
        let stored = defaults.integer(forKey: Self.keepKey)
        return stored > 0 ? stored : BackupSchedule.defaultKeep
    }
    public var lastBackupAt: Date? {
        let value = defaults.double(forKey: Self.lastAtKey)
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }
}

public enum AutoBackupError: LocalizedError, Equatable {
    case folderMissing(String)
    case noPassphrase

    public var errorDescription: String? {
        switch self {
        case .folderMissing(let path):
            "The backup folder isn't available: \(path). If it is on an external drive, connect it; the backup will be retried."
        case .noPassphrase:
            "No backup passphrase is saved in the Keychain, so a backup can't be made without you. Open Settings ▸ Backup and set up automatic backups again."
        }
    }
}

/// One automatic backup, as the app makes it on its schedule or with Back Up Now, and as the background agent makes
/// it with the app closed: the same steps either way, only the catalogue and the vault come from the caller.
///
/// It moves a backup kept on this Mac across once its folder is back (``PendingBackups``), takes a new one if one is
/// due, writes it to the folder or keeps it here while the folder is away, and removes the oldest beyond the number
/// to keep. Only one run makes a backup at a time (``BackupLock``). Never asks anything: the passphrase comes from
/// the Keychain, where the person put it when they set this up. The result, or why it failed, is left in the
/// preferences for Settings ▸ Backup. Nothing is written to the catalogue.
@MainActor
public struct AutoBackupRun {
    public enum Outcome: Equatable, Sendable {
        /// Automatic backups are off.
        case off
        /// Nothing due and nothing waiting to be moved.
        case nothingToDo
        /// Another run is making one.
        case busy
        case finished(Report)
        /// The reason, as Settings ▸ Backup shows it.
        case failed(String)
    }

    public struct Report: Equatable, Sendable {
        /// Backups kept on this Mac that were moved to the folder.
        public var moved: [String] = []
        /// The new backup's file name, if one was taken.
        public var taken: String?
        /// The new backup was kept on this Mac, because its folder was away.
        public var keptOnThisMac = false
        public var hosts = 0
        public var secrets = 0
    }

    public let settings: AutoBackupSettings
    public let pending: PendingBackups
    public let lock: BackupLock
    public let passphrases: any ExportPassphraseStore
    public var iterations: UInt32 = VaultArchive.defaultIterations

    public init(settings: AutoBackupSettings, pending: PendingBackups, lock: BackupLock, passphrases: any ExportPassphraseStore) {
        self.settings = settings
        self.pending = pending
        self.lock = lock
        self.passphrases = passphrases
    }

    /// Whether a run would do anything now: cheap, with no catalogue, Keychain or lock.
    public func hasWork(force: Bool = false, now: Date = Date()) -> Bool {
        guard settings.isEnabled else { return false }
        let isDue = force || BackupSchedule.isDue(lastBackupAt: settings.lastBackupAt, frequency: settings.frequency, now: now)
        return isDue || (settings.folderURL.map(Self.isFolder) == true && pending.count > 0)
    }

    /// Makes the backup. `catalogue` is asked for only once a backup is to be taken, and with the lock held.
    public func run(
        force: Bool = false, now: Date = Date(),
        catalogue: () throws -> ModelContext, vault: Vault, themes: [TerminalTheme]
    ) async -> Outcome {
        guard settings.isEnabled else { return .off }
        guard hasWork(force: force, now: now) else { return .nothingToDo }
        let defaults = settings.defaults
        let folder = settings.folderURL
        let isDue = force || BackupSchedule.isDue(lastBackupAt: settings.lastBackupAt, frequency: settings.frequency, now: now)

        // The app and the background agent (another process running this program) never make one at once.
        let held: BackupLock.Held?
        do {
            guard let taken = try lock.acquire() else {
                CerberusLog.info("backup", "Automatic backup left to the run already making one")
                return .busy
            }
            held = taken
        } catch {
            // A lock file that can't be opened must not stop backups; at worst two runs write at once.
            CerberusLog.caught(error, note: "taking the backup lock")
            held = nil
        }
        defer { held?.release() }

        var report = Report()
        do {
            guard let folder else { throw AutoBackupError.folderMissing("none chosen") }

            // One kept here while the folder was away goes across first, so it is pruned with the rest.
            if Self.isFolder(folder), pending.count > 0 {
                report.moved = try pending.deliver(to: folder)
                Self.prune(folder, keep: settings.keep)
                if !report.moved.isEmpty {
                    CerberusLog.info("backup", "Automatic backup moved to its folder: \(report.moved.joined(separator: ", "))")
                }
                defaults.removeObject(forKey: AutoBackupSettings.lastErrorKey)
            }
            guard isDue else { return .finished(report) }

            guard let passphrase = try passphrases.load(), !passphrase.isEmpty else { throw AutoBackupError.noPassphrase }
            let (data, summary) = try await BackupService.export(
                context: try catalogue(), vault: vault, options: BackupOptions(), passphrase: passphrase,
                iterations: iterations, themes: themes, defaults: defaults
            )
            let name = BackupSchedule.fileName(for: now)
            // Looked at again: the folder can come or go while the backup is made.
            if Self.isFolder(folder) {
                let url = folder.appendingPathComponent(name)
                try data.write(to: url, options: .atomic)
                Self.makePrivate(url)
                Self.prune(folder, keep: settings.keep)   // old ones go only after the new one is safely written
                CerberusLog.info("backup", "Automatic backup written: \(name) (\(summary.hosts) hosts, \(summary.secrets) secrets)")
            } else {
                try pending.hold(data, named: name)
                report.keptOnThisMac = true
                CerberusLog.info("backup", "Automatic backup kept on this Mac until its folder is back: \(name) (\(summary.hosts) hosts, \(summary.secrets) secrets)")
            }
            report.taken = name
            report.hosts = summary.hosts
            report.secrets = summary.secrets

            defaults.set(now.timeIntervalSince1970, forKey: AutoBackupSettings.lastAtKey)
            defaults.set(name, forKey: AutoBackupSettings.lastFileKey)
            defaults.removeObject(forKey: AutoBackupSettings.lastErrorKey)
            return .finished(report)
        } catch {
            CerberusLog.caught(error, note: "automatic backup")
            let reason = Self.describe(error)
            defaults.set(reason, forKey: AutoBackupSettings.lastErrorKey)
            return .failed(reason)
        }
    }

    static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? (error as? VaultError)?.description
            ?? (error as? ReadOnlyCatalogue.OpenError)?.description ?? error.localizedDescription
    }

    /// Readable only by this user, as the backups kept on this Mac are. Sealed anyway, so a folder that cannot hold
    /// permissions (some shares) is not a failure.
    static func makePrivate(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Removes the oldest automatic backups in `folder` beyond the number to keep.
    static func prune(_ folder: URL, keep: Int) {
        let present = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for old in BackupSchedule.namesToDelete(among: present, keep: keep) {
            do { try FileManager.default.removeItem(at: folder.appendingPathComponent(old)) } catch {
                CerberusLog.caught(error, note: "removing old backup \(old)")
            }
        }
    }
}
