import Foundation
import ServiceManagement
import CerberusModels
import CerberusVault

/// The launch agent that makes automatic backups while CerberusSSH is closed
/// (`LaunchAgents/com.mythicalsoft.CerberusSSH.backup.plist`, copied into the bundle's Contents/Library/LaunchAgents).
/// `launchd` runs the app's own program with `--background-backup` (see `BackgroundBackupMode`) every quarter of an
/// hour and when a drive or share is mounted. It is registered while automatic backups are on, and only then.
enum BackgroundBackupAgent {
    static let plistName = "com.mythicalsoft.CerberusSSH.backup.plist"

    static var service: SMAppService { .agent(plistName: plistName) }

    /// What Settings ▸ Backup says about it.
    enum State: Equatable {
        /// Not registered: automatic backups are off, or this is the UI-test build.
        case off
        /// Registered and allowed: backups run while the app is closed.
        case on
        /// Registered, but macOS is waiting for the person to allow it in System Settings ▸ General ▸ Login Items.
        case needsApproval
        /// It could not be registered; the app makes the backups while it is open, as before.
        case unavailable(String)
    }

    static var state: State {
        switch service.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        case .notRegistered: .off
        case .notFound: .unavailable("The background item is missing from the app.")
        @unknown default: .off
        }
    }
}

extension AppModel {
    /// Registers the agent while automatic backups are on and unregisters it while they are off, then notes its
    /// state. Called at launch and whenever automatic backups are turned on or off. Never in a UI test: the
    /// UI-test build keeps its secrets in memory, where a background run cannot reach them.
    func syncBackgroundBackupAgent() async {
        guard !UITesting.isActive else {
            backgroundBackupState = .off
            return
        }
        let service = BackgroundBackupAgent.service
        if AutoBackupSettings().isEnabled {
            if service.status != .enabled && service.status != .requiresApproval {
                do {
                    try service.register()
                    CerberusLog.info("backup", "Background backups registered")
                } catch {
                    CerberusLog.caught(error, note: "registering background backups")
                    // Waiting for approval is reported as an error too; the status says which it is.
                    if service.status != .requiresApproval {
                        backgroundBackupState = .unavailable(error.localizedDescription)
                        return
                    }
                }
            }
        } else if service.status == .enabled || service.status == .requiresApproval {
            do {
                try await service.unregister()
                CerberusLog.info("backup", "Background backups unregistered")
            } catch {
                CerberusLog.caught(error, note: "unregistering background backups")
            }
        }
        backgroundBackupState = BackgroundBackupAgent.state
    }

    /// Looks again (the person may have allowed it in System Settings since).
    func refreshBackgroundBackupState() {
        guard !UITesting.isActive else { return }
        if case .unavailable = backgroundBackupState { return }
        backgroundBackupState = BackgroundBackupAgent.state
    }
}
