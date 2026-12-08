import Testing
import Foundation
import SwiftData
import CerberusModels
@testable import CerberusVault

@MainActor
@Suite("Themes and preferences in a backup", .serialized)
struct BackupExtrasTests {
    private let fast: UInt32 = 1_000

    private func makeContext() throws -> ModelContext { ModelContext(try CerberusSchema.localContainer(inMemory: true)) }
    private func makeVault() async throws -> Vault {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        return vault
    }
    private func makeDefaults() -> UserDefaults {
        let name = "cerberus-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
    private func theme(_ name: String, id: String = CustomThemes.newID()) -> TerminalTheme {
        var theme = ThemeCatalog.theme(id: "nord")
        theme.id = id
        theme.name = name
        return theme
    }
    private func roundTrip(_ source: ModelContext, vault: Vault, options: BackupOptions = BackupOptions(),
                           themes: [TerminalTheme] = [], defaults: UserDefaults) async throws -> BackupArchive {
        let (file, _) = try await BackupService.export(context: source, vault: vault, options: options, passphrase: "pw",
                                                       iterations: fast, themes: themes, defaults: defaults)
        return try await BackupService.open(file: file, passphrase: "pw", minimumIterations: fast)
    }

    // MARK: Themes

    @Test("The person's own themes travel, and a host keeps naming its theme")
    func themesTravel() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let mine = theme("Mine")
        let host = SSHHost(name: "h", hostname: "h.example")
        host.themeID = mine.id
        source.insert(host)
        try source.save()
        let archive = try await roundTrip(source, vault: vault, themes: [mine], defaults: makeDefaults())
        #expect(archive.themes?.map(\.name) == ["Mine"])

        let target = try makeContext()
        let result = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault, currentThemes: [])
        #expect(result.themes?.map(\.id) == [mine.id], "the id is what the host names")
        #expect(try target.fetch(FetchDescriptor<SSHHost>()).first?.themeID == mine.id)
    }

    @Test("A backup with no themes leaves this Mac's themes alone")
    func noThemes() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let archive = try await roundTrip(source, vault: vault, defaults: makeDefaults())
        #expect(archive.themes == nil)
        let result = try await BackupService.apply(archive, mode: .replace, context: try makeContext(), vault: vault, currentThemes: [theme("Keep")])
        #expect(result.themes == nil, "nil means: do not touch the saved themes")
    }

    @Test("Merging themes: this Mac's win unless the file is preferred; Replace takes the file's; bundled ids cannot be taken")
    func mergeRules() {
        let here = theme("Here", id: "custom-1")
        let there = StoredTheme(theme("There", id: "custom-1"))
        let other = StoredTheme(theme("Other", id: "custom-2"))
        #expect(CustomThemes.merged(current: [here], imported: [there, other], preferImported: false, replacingAll: false).map(\.name) == ["Here", "Other"])
        #expect(CustomThemes.merged(current: [here], imported: [there, other], preferImported: true, replacingAll: false).map(\.name) == ["There", "Other"])
        #expect(CustomThemes.merged(current: [here], imported: [other], preferImported: true, replacingAll: true).map(\.name) == ["Other"])
        let bundled = StoredTheme(theme("Pretender", id: "nord"))
        let merged = CustomThemes.merged(current: [], imported: [bundled], preferImported: true, replacingAll: false)
        #expect(merged.count == 1 && merged[0].id != "nord" && CustomThemes.isCustom(merged[0].id))
        var broken = StoredTheme(theme("Broken", id: "custom-9")); broken.ansi = [1, 2, 3]
        #expect(CustomThemes.merged(current: [], imported: [broken], preferImported: true, replacingAll: false).isEmpty)
    }

    // MARK: Preferences

    private func configuredSettings(_ context: ModelContext) -> AppSettings {
        let settings = AppSettings()
        settings.defaultThemeID = "dracula"; settings.fontName = "Menlo-Regular"; settings.fontSize = 15
        settings.scrollbackLines = 50_000; settings.defaultTerminalType = "xterm"
        settings.cursorStyleRawValue = TerminalCursorStyle.steadyBar.rawValue
        settings.logRetentionDays = 7; settings.logMaxMegabytes = 256
        context.insert(settings)
        return settings
    }

    @Test("Appearance and behaviour preferences travel and are restored on request")
    func preferencesTravel() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        _ = configuredSettings(source)
        try source.save()
        let sourceDefaults = makeDefaults()
        sourceDefaults.set(true, forKey: ThemeCatalog.followSystemKey)
        sourceDefaults.set(false, forKey: "confirmClosingLiveTab")
        sourceDefaults.set(2, forKey: "connectionLogLevel")
        sourceDefaults.set(2, forKey: "appAppearance")
        let archive = try await roundTrip(source, vault: vault, defaults: sourceDefaults)
        let preferences = try #require(archive.preferences)
        #expect(preferences.fontSize == 15 && preferences.defaultThemeID == "dracula")

        // Not asked for: nothing changes.
        let target = try makeContext()
        let targetDefaults = makeDefaults()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault, restorePreferences: false, defaults: targetDefaults)
        #expect(try target.fetch(FetchDescriptor<AppSettings>()).isEmpty)
        #expect(targetDefaults.object(forKey: ThemeCatalog.followSystemKey) == nil)

        // Asked for.
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault, restorePreferences: true, defaults: targetDefaults)
        let settings = try #require(try target.fetch(FetchDescriptor<AppSettings>()).first)
        #expect(settings.defaultThemeID == "dracula" && settings.fontName == "Menlo-Regular" && settings.fontSize == 15)
        #expect(settings.scrollbackLines == 50_000 && settings.defaultTerminalType == "xterm")
        #expect(settings.cursorStyle == .steadyBar && settings.logRetentionDays == 7 && settings.logMaxMegabytes == 256)
        #expect(targetDefaults.bool(forKey: ThemeCatalog.followSystemKey))
        #expect(targetDefaults.object(forKey: "confirmClosingLiveTab") as? Bool == false)
        #expect(targetDefaults.integer(forKey: "connectionLogLevel") == 2)
        #expect(targetDefaults.integer(forKey: "appAppearance") == 2, "the app stays dark on the new Mac")
    }

    @Test("Choosing not to include preferences leaves them out of the file")
    func excluded() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        _ = configuredSettings(source)
        let archive = try await roundTrip(source, vault: vault, options: BackupOptions(includePreferences: false), defaults: makeDefaults())
        #expect(archive.preferences == nil)
    }

    @Test("Security and this Mac's own settings never go in a file, and a file cannot set them")
    func securityStaysHome() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let settings = configuredSettings(source)
        settings.biometricGatePolicy = "never"
        settings.syncCatalogueEnabled = true; settings.syncVaultEnabled = true
        let defaults = makeDefaults()
        for key in ["autoBackupFolder", "agentSocketPath", "firstLaunchImportOffered"] {
            defaults.set(true, forKey: key)
        }
        let archive = try await roundTrip(source, vault: vault, defaults: defaults)
        let text = String(decoding: try archive.encoded(), as: UTF8.self)
        for word in ["biometricGatePolicy", "never", "sync", "autoBackup", "agentSocket", "firstLaunch"] {
            #expect(!text.contains(word), "\(word) is in a backup")
        }

        // A hand-made record that tries: only the listed keys are taken, the security settings are untouched.
        var forged = PreferencesRecord()
        forged.flags = ["autoBackupEnabled": true, "reopenTabsAtLaunch": true]
        forged.numbers = ["connectionLogLevel": 99]
        let target = AppSettings()
        target.biometricGatePolicy = "always"
        let targetDefaults = makeDefaults()
        forged.restore(into: target, defaults: targetDefaults)
        #expect(target.biometricGatePolicy == "always")
        #expect(targetDefaults.object(forKey: "autoBackupEnabled") == nil, "a setting that belongs to this Mac was set by a file")
        #expect(targetDefaults.bool(forKey: "reopenTabsAtLaunch"))
        #expect(targetDefaults.integer(forKey: "connectionLogLevel") == 3, "a value out of range is clamped")
    }

    @Test("The two safety switches only move towards safe, and values are kept in range")
    func safeDirectionAndRanges() {
        var record = PreferencesRecord()
        record.allowRemoteClipboardWrite = true     // a file asking for the weaker setting
        record.confirmMultilinePaste = false         // likewise
        record.scrollbackLines = 5_000_000; record.fontSize = 400; record.cursorStyle = "not-a-style"
        let safe = AppSettings()
        safe.allowRemoteClipboardWrite = false; safe.confirmMultilinePaste = true
        record.restore(into: safe, defaults: makeDefaults())
        #expect(!safe.allowRemoteClipboardWrite && safe.confirmMultilinePaste, "a file weakened a safety switch")
        #expect(safe.scrollbackLines == 200_000 && safe.fontSize == 32)
        #expect(safe.cursorStyle == AppSettings().cursorStyle, "an unknown cursor style was taken")

        // The other way is allowed: a file can make it stricter.
        var strict = PreferencesRecord()
        strict.allowRemoteClipboardWrite = false; strict.confirmMultilinePaste = true
        let lax = AppSettings()
        lax.allowRemoteClipboardWrite = true; lax.confirmMultilinePaste = false
        strict.restore(into: lax, defaults: makeDefaults())
        #expect(!lax.allowRemoteClipboardWrite && lax.confirmMultilinePaste)
    }

    @Test("The keys that travel are real keys the app uses")
    func keysAreReal() {
        #expect(PreferencesRecord.flagKeys.contains(ThemeCatalog.followSystemKey))
        for key in PreferencesRecord.flagKeys + PreferencesRecord.numberKeys {
            #expect(!key.lowercased().contains("lock") && !key.lowercased().contains("gate") && !key.lowercased().contains("backup"),
                    "\(key) looks like a security or per-Mac setting")
        }
    }

    @Test("The frozen 0.1.7 file restores with preferences asked for, and leaves them as they were")
    func frozenFileWithPreferencesRequested() async throws {
        let vault = try await makeVault()
        let file = try #require(Data(base64Encoded: FrozenBackup.frozenSealed))
        let archive = try await BackupService.open(file: file, passphrase: FrozenBackup.passphrase)
        let context = try makeContext()
        let mine = AppSettings(); mine.fontSize = 17
        context.insert(mine)
        let defaults = makeDefaults()
        let result = try await BackupService.apply(archive, mode: .merge, context: context, vault: vault, restorePreferences: true, defaults: defaults)
        #expect(mine.fontSize == 17 && result.themes == nil)
    }
}
