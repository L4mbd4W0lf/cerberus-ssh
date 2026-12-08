import Foundation
import CerberusModels

/// The preferences a backup carries: how the terminal looks and how the app behaves, so a new Mac feels
/// like the old one. **Not** security: the gate policy, sync and anything that belongs to this Mac
/// (the automatic-backup folder, the agent's socket path, "first launch already offered") never travel, and a
/// switch that makes the terminal safer here cannot be made weaker by a file (see ``restore(into:defaults:)``).
///
/// Every field is optional so a record from a later version, or one that leaves something out, still reads.
public struct PreferencesRecord: Codable, Sendable, Equatable {
    // The settings record (Settings ▸ Appearance and ▸ Recordings).
    public var defaultThemeID: String?
    public var fontName: String?
    public var fontSize: Double?
    public var scrollbackLines: Int?
    public var defaultTerminalType: String?
    public var cursorStyle: String?
    public var allowRemoteClipboardWrite: Bool?
    public var confirmMultilinePaste: Bool?
    public var logRetentionDays: Int?
    public var logMaxMegabytes: Int?
    /// User-defaults switches, by key, from ``flagKeys`` only.
    public var flags: [String: Bool]?
    /// User-defaults numbers, by key, from ``numberKeys`` only.
    public var numbers: [String: Int]?

    public init() {}

    /// The user-defaults switches that travel: follow the system's light and dark, the sidebar's double-click, asking
    /// before closing, reopening tabs, and copying file ownership. Anything not listed here is never written or read.
    public static let flagKeys = [
        ThemeCatalog.followSystemKey, "collapseSubgroupsOnDoubleClick", "confirmClosingLiveTab",
        "reopenTabsAtLaunch", "filesCopyOwnership",
    ]
    /// The user-defaults numbers that travel: the connection log's detail (0 to 3) and the app's light or dark (0 to 2).
    public static let numberKeys = ["connectionLogLevel", "appAppearance"]

    // MARK: Capture

    /// What is set now. `settings` may be nil (nothing saved yet); a user-defaults key never set is left out, so
    /// restoring it leaves that key at whatever its default is.
    public static func capture(settings: AppSettings?, defaults: UserDefaults = .standard) -> PreferencesRecord {
        var record = PreferencesRecord()
        if let settings {
            record.defaultThemeID = settings.defaultThemeID
            record.fontName = settings.fontName
            record.fontSize = settings.fontSize
            record.scrollbackLines = settings.scrollbackLines
            record.defaultTerminalType = settings.defaultTerminalType
            record.cursorStyle = settings.cursorStyleRawValue
            record.allowRemoteClipboardWrite = settings.allowRemoteClipboardWrite
            record.confirmMultilinePaste = settings.confirmMultilinePaste
            record.logRetentionDays = settings.logRetentionDays
            record.logMaxMegabytes = settings.logMaxMegabytes
        }
        let flags = Dictionary(uniqueKeysWithValues: flagKeys.compactMap { key in
            (defaults.object(forKey: key) as? Bool).map { (key, $0) }
        })
        let numbers = Dictionary(uniqueKeysWithValues: numberKeys.compactMap { key in
            (defaults.object(forKey: key) as? Int).map { (key, $0) }
        })
        record.flags = flags.isEmpty ? nil : flags
        record.numbers = numbers.isEmpty ? nil : numbers
        return record
    }

    // MARK: Restore

    /// Puts these preferences in place. Values are checked as the settings screens check them (a scrollback of a
    /// million lines is not taken), a cursor style or key this version does not know is skipped, and the two
    /// safety switches only ever move towards safe: remote clipboard writes stay off if they are off here, and the
    /// multi-line paste question stays on if it is on here.
    public func restore(into settings: AppSettings, defaults: UserDefaults = .standard) {
        if let defaultThemeID, !defaultThemeID.isEmpty { settings.defaultThemeID = defaultThemeID }
        if let fontName, !fontName.isEmpty { settings.fontName = fontName }
        if let fontSize { settings.fontSize = min(max(fontSize, 9), 32) }
        if let scrollbackLines { settings.scrollbackLines = min(max(scrollbackLines, 1_000), 200_000) }
        if let defaultTerminalType, !defaultTerminalType.isEmpty { settings.defaultTerminalType = defaultTerminalType }
        if let cursorStyle, TerminalCursorStyle(rawValue: cursorStyle) != nil { settings.cursorStyleRawValue = cursorStyle }
        if let allowRemoteClipboardWrite { settings.allowRemoteClipboardWrite = settings.allowRemoteClipboardWrite && allowRemoteClipboardWrite }
        if let confirmMultilinePaste { settings.confirmMultilinePaste = settings.confirmMultilinePaste || confirmMultilinePaste }
        if let logRetentionDays { settings.logRetentionDays = max(logRetentionDays, 0) }
        if let logMaxMegabytes { settings.logMaxMegabytes = max(logMaxMegabytes, 0) }
        for (key, value) in flags ?? [:] where Self.flagKeys.contains(key) { defaults.set(value, forKey: key) }
        for (key, value) in numbers ?? [:] where Self.numberKeys.contains(key) { defaults.set(min(max(value, 0), 3), forKey: key) }
    }
}
