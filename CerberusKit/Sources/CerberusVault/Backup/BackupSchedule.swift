import Foundation

/// How often an automatic backup is taken.
public enum BackupFrequency: String, CaseIterable, Identifiable, Sendable {
    case daily, weekly, monthly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .daily: "Every day"
        case .weekly: "Every week"
        case .monthly: "Every month"
        }
    }

    /// Thirty days for a month: the schedule is a nudge to keep copies fresh, not a calendar.
    public var interval: TimeInterval {
        switch self {
        case .daily: 24 * 3600
        case .weekly: 7 * 24 * 3600
        case .monthly: 30 * 24 * 3600
        }
    }

    public init(stored: String) { self = BackupFrequency(rawValue: stored) ?? .weekly }
}

/// The pure rules behind automatic backups: when one is due, what the files are called, and
/// which old ones to remove. Kept apart from the app so each can be tested.
public enum BackupSchedule {
    public static let filePrefix = "CerberusSSH auto "
    public static let fileExtension = "cerberusvault"
    public static let keepChoices = [3, 5, 10, 20, 50]
    public static let defaultKeep = 10

    public static func isDue(lastBackupAt: Date?, frequency: BackupFrequency, now: Date = Date()) -> Bool {
        guard let lastBackupAt else { return true }
        return now.timeIntervalSince(lastBackupAt) >= frequency.interval
    }

    public static func nextDue(lastBackupAt: Date?, frequency: BackupFrequency, now: Date = Date()) -> Date {
        guard let lastBackupAt else { return now }
        return max(now, lastBackupAt.addingTimeInterval(frequency.interval))
    }

    /// `CerberusSSH auto 2026-11-02 220412.cerberusvault`: sorts by time as plain text.
    public static func fileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        return "\(filePrefix)\(formatter.string(from: date)).\(fileExtension)"
    }

    /// Only files this feature made. A person's own exports in the same folder are never touched.
    public static func isAutomaticBackup(_ name: String) -> Bool {
        name.hasPrefix(filePrefix) && name.hasSuffix(".\(fileExtension)")
    }

    /// The oldest automatic backups beyond `keep`, by the time in their names. At least one is
    /// always kept, whatever `keep` says.
    public static func namesToDelete(among names: [String], keep: Int) -> [String] {
        let keep = max(1, keep)
        let ours = names.filter(isAutomaticBackup).sorted(by: >)
        return ours.count > keep ? Array(ours.dropFirst(keep)) : []
    }
}
