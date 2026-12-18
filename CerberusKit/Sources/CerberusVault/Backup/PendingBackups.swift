import Foundation

/// An automatic backup that came due while its folder was not there (a network share or an
/// external drive not connected), kept on this Mac until the folder is back and then moved across.
///
/// Only the newest is kept: each backup is a whole snapshot, so an older one waiting adds nothing.
/// A backup is removed from here only once its copy in the folder reads back byte for byte the
/// same and is a sealed archive, so a folder that goes away again in the middle of a move loses
/// nothing: the copy is made under a hidden name first, which is neither taken for a backup nor
/// pruned as one, and is cleared away on the next delivery.
public struct PendingBackups: Sendable {
    public let folder: URL

    public init(folder: URL = PendingBackups.defaultFolder) {
        self.folder = folder
    }

    public static var defaultFolder: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("CerberusSSH", isDirectory: true)
            .appendingPathComponent("PendingBackups", isDirectory: true)
    }

    /// What an unfinished copy in the backup folder is called: hidden, and never an automatic backup's name.
    static let partialMarker = ".partial-"

    static func partialName(for name: String) -> String { ".\(name)\(partialMarker)\(UUID().uuidString)" }

    static func isPartial(_ name: String) -> Bool {
        name.hasPrefix(".\(BackupSchedule.filePrefix)") && name.contains(".\(BackupSchedule.fileExtension)\(partialMarker)")
    }

    /// The backups waiting, oldest first.
    public func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter(BackupSchedule.isAutomaticBackup).sorted()
    }

    public var count: Int { names().count }

    /// Keeps `data` as the one backup waiting, in place of any older one.
    public func hold(_ data: Data, named name: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        // The older ones go only once the new one is safely written.
        for old in names() where old != name {
            try? fm.removeItem(at: folder.appendingPathComponent(old))
        }
    }

    public enum DeliveryError: Error, LocalizedError, Equatable {
        /// The copy in the folder did not read back as the backup that was written.
        case copyDiffers(String)

        public var errorDescription: String? {
            switch self {
            case .copyDiffers(let name):
                "The backup waiting on this Mac (\(name)) could not be copied to the backup folder intact. It is kept on this Mac, and the copy will be tried again."
            }
        }
    }

    /// Moves every backup waiting into `destination`, oldest first, and returns the names moved.
    /// Each is checked there before the one on this Mac is removed. Pruning the destination to the
    /// number to keep is left to the caller, as for a backup written straight there.
    @discardableResult
    public func deliver(to destination: URL) throws -> [String] {
        let fm = FileManager.default
        let waiting = names()
        guard !waiting.isEmpty else { return [] }

        // Unfinished copies from a move that was cut off.
        for leftover in ((try? fm.contentsOfDirectory(atPath: destination.path)) ?? []) where Self.isPartial(leftover) {
            try? fm.removeItem(at: destination.appendingPathComponent(leftover))
        }

        var delivered: [String] = []
        for name in waiting {
            let local = folder.appendingPathComponent(name)
            let data = try Data(contentsOf: local)
            // One that is not a sealed backup could never be restored, and would hold up every move after it.
            guard (try? VaultArchive.inspectHeader(data, minimumIterations: 1)) != nil else {
                try fm.removeItem(at: local)
                continue
            }
            let final = destination.appendingPathComponent(name)

            // Already there and whole: the last move got that far and stopped before removing ours.
            if (try? Data(contentsOf: final)) == data {
                try fm.removeItem(at: local)
                delivered.append(name)
                continue
            }

            let partial = destination.appendingPathComponent(Self.partialName(for: name))
            do {
                try data.write(to: partial)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)   // as one written there directly
                guard try Data(contentsOf: partial) == data else { throw DeliveryError.copyDiffers(name) }
                if fm.fileExists(atPath: final.path) {
                    _ = try fm.replaceItemAt(final, withItemAt: partial)
                } else {
                    try fm.moveItem(at: partial, to: final)
                }
            } catch {
                try? fm.removeItem(at: partial)
                throw error
            }
            try fm.removeItem(at: local)
            delivered.append(name)
        }
        return delivered
    }

    /// Everything waiting, gone: for erasing all data.
    public func removeAll() {
        try? FileManager.default.removeItem(at: folder)
    }
}
