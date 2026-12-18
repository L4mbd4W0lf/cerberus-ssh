import SwiftUI
import SwiftData
import AppKit
import ServiceManagement
import CerberusModels
import CerberusVault

extension AppModel {
    /// Where automatic backups wait while their folder is not there (a throwaway folder in a UI test).
    var pendingBackups: PendingBackups {
        PendingBackups(folder: UITesting.isActive ? UITesting.pendingBackupFolder : PendingBackups.defaultFolder)
    }

    /// Held while an automatic backup is made, by this app or the background agent (a throwaway file in a UI test).
    var backupLock: BackupLock {
        BackupLock(url: UITesting.isActive ? UITesting.pendingBackupFolder.deletingLastPathComponent().appendingPathComponent("cerberus-uitest-backup.lock") : BackupLock.defaultURL)
    }

    /// The automatic backup as this app makes it (the background agent makes the same one, see `BackgroundBackupMode`).
    var autoBackupRun: AutoBackupRun {
        AutoBackupRun(settings: AutoBackupSettings(), pending: pendingBackups, lock: backupLock, passphrases: exportPassphrases)
    }

    /// Takes a backup if one is due (or `force`), or moves one kept on this Mac to its folder once the folder is back
    /// (see `AutoBackupRun`). A failure is remembered and shown in Settings ▸ Backup, and the next check tries again.
    func runAutoBackup(force: Bool = false) async {
        autoBackupsWaiting = pendingBackups.count
        guard !isAutoBackupRunning, let context, isVaultReady else { return }
        noteBackgroundBackups(in: context)
        let run = autoBackupRun
        guard run.hasWork(force: force) else { return }

        isAutoBackupRunning = true
        defer {
            isAutoBackupRunning = false
            autoBackupsWaiting = pendingBackups.count
        }
        let outcome = await run.run(force: force, catalogue: { context }, vault: vault, themes: customThemes)
        if case .finished(let report) = outcome, report.taken != nil { noteBackgroundBackups(in: context) }
    }

    /// The background agent writes nothing to the catalogue, so a backup it took counts as the last export only
    /// once the app sees it here (the app's own runs come this way too).
    func noteBackgroundBackups(in context: ModelContext) {
        guard let last = AutoBackupSettings().lastBackupAt else { return }
        let settings = appSettings(in: context)
        if settings.lastExportAt.map({ $0 < last }) ?? true {
            settings.lastExportAt = last
            context.saveLogged()
        }
    }

    /// Registers the background agent if automatic backups are on, then checks soon after launch and every quarter of
    /// an hour while the app is open. With the agent allowed to run, the backups are its job, whether the app is open
    /// or not, and the app only notes what it did; without it (waiting for approval, or not available), the app makes
    /// them itself, as it did before there was an agent.
    func startAutoBackupSchedule() {
        autoBackupTask?.cancel()
        autoBackupTask = Task { [weak self] in
            await self?.syncBackgroundBackupAgent()
            while !Task.isCancelled {
                await self?.autoBackupCheck()
                try? await Task.sleep(for: .seconds(15 * 60))
            }
        }
    }

    private func autoBackupCheck() async {
        refreshBackgroundBackupState()
        if backgroundBackupState == .on {
            autoBackupsWaiting = pendingBackups.count
            if let context { noteBackgroundBackups(in: context) }
        } else {
            await runAutoBackup()
        }
    }
}

// MARK: - Settings section

struct AutoBackupSection: View {
    let hasFirstBackup: Bool

    @Environment(AppModel.self) private var app
    @AppStorage(AutoBackupSettings.enabledKey) private var enabled = false
    @AppStorage(AutoBackupSettings.folderKey) private var folder = ""
    @AppStorage(AutoBackupSettings.frequencyKey) private var frequencyRaw = BackupFrequency.weekly.rawValue
    @AppStorage(AutoBackupSettings.keepKey) private var keep = BackupSchedule.defaultKeep
    @AppStorage(AutoBackupSettings.lastAtKey) private var lastAt = 0.0
    @AppStorage(AutoBackupSettings.lastErrorKey) private var lastError = ""
    @State private var isSettingUp = false

    private var frequency: BackupFrequency { BackupFrequency(stored: frequencyRaw) }
    private var last: Date? { lastAt > 0 ? Date(timeIntervalSince1970: lastAt) : nil }

    var body: some View {
        Section("Automatic backups") {
            if !hasFirstBackup && !enabled {
                Text("Make your first backup above. Once you have, CerberusSSH can keep making them for you into a folder you choose.")
                    .settingsAnchor(.automaticBackups)
                    .font(.callout).foregroundStyle(.secondary)
            } else if !enabled {
                Button("Set Up Automatic Backups…", systemImage: "clock.arrow.2.circlepath") { isSettingUp = true }
                    .settingsAnchor(.automaticBackups)
                Text("Saves a fresh encrypted backup to a folder on a schedule, and removes the oldest ones, so a recent copy is always there.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                LabeledContent("Folder") {
                    Text(folder).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                }
                .settingsAnchor(.automaticBackups)
                LabeledContent("Schedule", value: "\(frequency.title), keeping the last \(keep)")
                LabeledContent("Last automatic backup") {
                    if let last { Text(last.formatted(date: .abbreviated, time: .shortened)) }
                    else { Text("None yet").foregroundStyle(.secondary) }
                }
                if lastError.isEmpty, app.isAutoBackupRunning == false {
                    LabeledContent("Next") {
                        Text(BackupSchedule.nextDue(lastBackupAt: last, frequency: frequency)
                            .formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    }
                }
                if app.autoBackupsWaiting > 0 {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(app.autoBackupsWaiting == 1 ? "1 backup waiting for the folder" : "\(app.autoBackupsWaiting) backups waiting for the folder",
                              systemImage: "externaldrive.badge.questionmark")
                        Text("The folder isn't there (a drive or share not connected?), so the backup is kept on this Mac and moved there once it is back: \(folder)")
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if !lastError.isEmpty {
                    Label(lastError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.statusWarning).font(.callout)
                }
                HStack {
                    Button("Back Up Now", systemImage: "arrow.clockwise") { Task { await app.runAutoBackup(force: true) } }
                        .disabled(app.isAutoBackupRunning)
                    Button("Change…", systemImage: "slider.horizontal.3") { isSettingUp = true }
                    Button("Turn Off", systemImage: "xmark.circle") {
                        enabled = false
                        Task { await app.syncBackgroundBackupAgent() }
                    }
                    if app.isAutoBackupRunning { ProgressView().controlSize(.small) }
                }
                BackgroundBackupStatus(state: app.backgroundBackupState)
                Text("The passphrase is kept in the Keychain (on this Mac, and on your others if you share it in Settings ▸ Advanced) so backups can be made without you. Backups made this way include your secrets.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $isSettingUp) { AutoBackupSetupSheet() }
        .task { app.refreshBackgroundBackupState() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            app.refreshBackgroundBackupState()   // back from System Settings, where it may have been allowed
        }
    }
}

/// Whether backups also run while the app is closed, and what to do when macOS is waiting for permission.
private struct BackgroundBackupStatus: View {
    let state: BackgroundBackupAgent.State

    var body: some View {
        switch state {
        case .off:
            EmptyView()
        case .on:
            Label("Backups also run while CerberusSSH is closed.", systemImage: "moon.zzz")
                .font(.callout).foregroundStyle(.secondary)
        case .needsApproval:
            VStack(alignment: .leading, spacing: 6) {
                Label("macOS needs your permission for CerberusSSH to make backups while it is closed. Until then they are made only while it is open.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.statusWarning).font(.callout)
                Button("Open Login Items Settings…", systemImage: "gearshape") { SMAppService.openSystemSettingsLoginItems() }
                Text("Turn on CerberusSSH under \u{201C}Allow in the Background\u{201D}.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .unavailable(let reason):
            Label("Backups are made only while CerberusSSH is open: \(reason)", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Setup

struct AutoBackupSetupSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    @State private var folder = AutoBackupSettings().folderURL?.path ?? ""
    @State private var frequency = AutoBackupSettings().frequency
    @State private var keep = AutoBackupSettings().keep
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var hasSaved = false
    @State private var useSaved = true
    @State private var isWorking = false
    @State private var error: String?

    private var strength: PassphraseStrength { PassphraseStrength(passphrase) }
    private var passphraseReady: Bool {
        (hasSaved && useSaved) || (!passphrase.isEmpty && passphrase == confirmation)
    }
    private var canSave: Bool { !folder.isEmpty && passphraseReady && !isWorking }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Automatic Backups", systemImage: "clock.arrow.2.circlepath").font(.title2.bold())

            GroupBox("Where and how often") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(folder.isEmpty ? "No folder chosen" : folder)
                            .foregroundStyle(folder.isEmpty ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…", action: chooseFolder)
                    }
                    Picker("Frequency", selection: $frequency) {
                        ForEach(BackupFrequency.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Keep", selection: $keep) {
                        ForEach(BackupSchedule.keepChoices, id: \.self) { Text("the last \($0) backups").tag($0) }
                    }
                    Text("Older automatic backups are removed. Files you export yourself are never touched.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Passphrase") {
                VStack(alignment: .leading, spacing: 6) {
                    if hasSaved {
                        Toggle("Use the passphrase already saved in the Keychain", isOn: $useSaved)
                    }
                    if !(hasSaved && useSaved) {
                        SecureField("Passphrase", text: $passphrase)
                        SecureField("Confirm passphrase", text: $confirmation)
                        HStack {
                            ProgressView(value: strength.fraction).tint(strength.color).frame(width: 120)
                            Text(strength.label).font(.caption).foregroundStyle(strength.color)
                        }
                        if !confirmation.isEmpty && confirmation != passphrase {
                            Text("The passphrases don't match.").font(.caption).foregroundStyle(Color.statusBad)
                        }
                    }
                    Text("It is saved in the Keychain so backups can run without you. You need it to restore, so keep a copy somewhere else too: it will not help if this Mac is lost, unless you share it with your other Macs (Settings ▸ Advanced).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Label("These backups include your passwords and keys, sealed with that passphrase.", systemImage: "lock.shield")
                .font(.callout).foregroundStyle(.secondary)

            if let error { Label(error, systemImage: "xmark.octagon").foregroundStyle(Color.statusBad) }

            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Turn On") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task {
            hasSaved = ((try? app.exportPassphrases.load()) ?? nil) != nil
            useSaved = hasSaved
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder for automatic backups"
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }

    private func save() async {
        isWorking = true
        defer { isWorking = false }
        error = nil
        // Unattended backups include every secret, so turning them on is an export.
        guard await app.gate(.export, reason: "Turn on automatic backups of your vault", declined: $error) else { return }
        // The folder has to be writable now, not at the first backup.
        let probe = URL(fileURLWithPath: folder).appendingPathComponent(".cerberus-write-test-\(UUID().uuidString)")
        do {
            try Data().write(to: probe)
            try FileManager.default.removeItem(at: probe)
        } catch {
            CerberusLog.caught(error, note: "checking the backup folder")
            self.error = "CerberusSSH can't write to that folder: \(error.localizedDescription)"
            return
        }
        do {
            if !(hasSaved && useSaved) { try app.exportPassphrases.save(passphrase) }
        } catch {
            CerberusLog.caught(error)
            self.error = "Could not save the passphrase in the Keychain: \(error.localizedDescription)"
            return
        }
        let defaults = AutoBackupSettings().defaults
        defaults.set(folder, forKey: AutoBackupSettings.folderKey)
        defaults.set(frequency.rawValue, forKey: AutoBackupSettings.frequencyKey)
        defaults.set(keep, forKey: AutoBackupSettings.keepKey)
        defaults.removeObject(forKey: AutoBackupSettings.lastErrorKey)
        defaults.set(true, forKey: AutoBackupSettings.enabledKey)
        passphrase = ""
        confirmation = ""
        dismiss()
        await app.syncBackgroundBackupAgent()
        // The first automatic backup is taken now, so a problem shows while the person is here.
        await app.runAutoBackup(force: true)
    }
}
