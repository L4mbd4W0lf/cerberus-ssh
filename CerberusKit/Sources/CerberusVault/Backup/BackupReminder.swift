import Foundation

/// When to nudge the user to export: the vault holds secrets and no
/// export has been taken for 90 days. It applies regardless of sync state, because
/// iCloud propagates deletions and is not a backup.
public enum BackupReminder {
    public static let staleAfter: TimeInterval = 90 * 24 * 60 * 60

    public static func isDue(lastExportAt: Date?, hasSecrets: Bool, now: Date = Date()) -> Bool {
        guard hasSecrets else { return false }
        guard let lastExportAt else { return true }
        return now.timeIntervalSince(lastExportAt) > staleAfter
    }
}
