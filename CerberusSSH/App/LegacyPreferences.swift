import Foundation
import CerberusModels

/// Builds up to 0.3 were identified as `com.cerberusssh`, and macOS keeps an app's preferences under its identifier.
/// The first launch under `com.mythicalsoft.CerberusSSH` copies the old preferences over, once, without replacing
/// anything already set. The old file stays, so an older build still finds its own.
enum LegacyPreferences {
    static let oldDomain = "com.cerberusssh"
    private static let doneKey = "importedLegacyPreferences"

    static func importIfNeeded() {
        let defaults = UserDefaults.standard
        guard let id = Bundle.main.bundleIdentifier, id != oldDomain, !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }
        guard let old = defaults.persistentDomain(forName: oldDomain), !old.isEmpty else { return }
        var merged = defaults.persistentDomain(forName: id) ?? [:]
        var copied = 0
        for (key, value) in old where merged[key] == nil {
            merged[key] = value
            copied += 1
        }
        defaults.setPersistentDomain(merged, forName: id)
        CerberusLog.info("app", "copied \(copied) preference(s) from \(oldDomain)")
    }
}
