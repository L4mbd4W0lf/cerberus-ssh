import Foundation
import SwiftData
import CerberusModels
import CerberusVault

/// The app's own program run with `--background-backup`: one automatic backup with no window, Dock icon or
/// `NSApplication`, then it exits. This is what the background agent will run, whether the app is open or not.
///
/// It is the same program as the app on purpose: the vault's data key and the backup passphrase are Keychain items
/// trusted by the signature of the program that made them, so the same program reads them without a prompt.
///
/// It reads and changes nothing the app owns beyond the automatic-backup preferences, a backup kept on this Mac, and
/// the backup folder: the catalogue is read through ``ReadOnlyCatalogue`` (never migrated; a catalogue at another
/// version is skipped and the reason left for Settings ▸ Backup), and the vault is never prepared, so a Mac with no
/// data key yet gets no new one from here.
enum BackgroundBackupMode {
    static let argument = "--background-backup"

    static var isRequested: Bool { CommandLine.arguments.contains(argument) }

    /// What the process exits with, for `launchd` and the log.
    enum ExitCode: Int32 {
        case done = 0
        case failed = 1
        case notHere = 2
    }

    static func runAndExit() -> Never {
        Task { @MainActor in
            let code = await run()
            exit(code.rawValue)
        }
        dispatchMain()
    }

    @MainActor
    static func run() async -> ExitCode {
        // The UI-test build keeps its secrets in memory, in the app's own process, so there is nothing here to read.
        guard !UITesting.isActive else {
            CerberusLog.info("backup", "Background backup: not run in the UI-test build")
            return .notHere
        }
        let run = AutoBackupRun(
            settings: AutoBackupSettings(), pending: PendingBackups(), lock: BackupLock(),
            passphrases: KeychainExportPassphraseStore.app
        )
        var catalogue: ReadOnlyCatalogue?
        defer { catalogue?.close() }
        let outcome = await run.run(
            catalogue: {
                let opened = try ReadOnlyCatalogue()
                catalogue = opened
                return ModelContext(opened.container)
            },
            vault: Vault(), themes: AppModel.loadCustomThemes()
        )
        switch outcome {
        case .off:
            CerberusLog.info("backup", "Background backup: automatic backups are off")
            return .done
        case .nothingToDo:
            CerberusLog.info("backup", "Background backup: nothing due")
            return .done
        case .busy:
            return .done
        case .finished:
            return .done
        case .failed(let reason):
            CerberusLog.error("backup", "Background backup failed: \(reason)")
            return .failed
        }
    }
}
