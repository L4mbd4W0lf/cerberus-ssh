import CerberusModels
import SwiftUI

// MARK: - What Settings search can find

/// A setting that the search field in the Settings sidebar can find and jump to. The row it names is marked in its
/// pane with `.settingsAnchor(_:)`, which is what the window scrolls to and highlights.
///
/// **A new setting gets a case here and the anchor on its row.** The switches below are exhaustive, so a case cannot be
/// added without its title, category and search words.
enum SettingsAnchor: String, CaseIterable, Identifiable, Hashable {
    // Backup
    case exportBackup, clearPassphrase, automaticBackups
    // Identities
    case newIdentity
    // Keys
    case importKey, generateKey
    // Known Hosts
    case importKnownHosts
    // Appearance
    case appAppearance, defaultTheme, followAppearance, customThemes, font, fontSize, cursor, multilinePaste,
        remoteClipboard, scrollback
    // Behaviour
    case gatePolicy, reopenWorkspace, confirmClosing, copyOnSelect, textEditor, hostOrder, collapseSubfolders
    // Snippets
    case newSnippet
    // Recordings
    case showRecordings, recordingRetention
    // Connection
    case logVerbosity
    // Advanced
    case keychainCheck, sharePassphrase, vaultKeyInICloud, agentSocket, dataLocation, migrationBackups, eraseAllData
    // Experimental
    case optionArrows
    // About
    case version, licences

    var id: Self { self }

    /// What the result says: the setting's label, or close to it.
    var title: String {
        switch self {
        case .exportBackup: "Export or import a backup"
        case .clearPassphrase: "Clear the saved backup passphrase"
        case .automaticBackups: "Automatic backups"
        case .newIdentity: "New identity"
        case .importKey: "Import a key"
        case .generateKey: "Generate a key"
        case .importKnownHosts: "Import known_hosts"
        case .appAppearance: "Light or dark appearance"
        case .defaultTheme: "Default theme"
        case .followAppearance: "Follow the app's light or dark appearance"
        case .customThemes: "Your themes"
        case .font: "Font"
        case .fontSize: "Font size"
        case .cursor: "Cursor"
        case .multilinePaste: "Ask before pasting multiple lines"
        case .remoteClipboard: "Let programs on the server change my clipboard"
        case .scrollback: "Scrollback"
        case .gatePolicy: "Ask for Touch ID or password"
        case .reopenWorkspace: "Reopen tabs and windows at start"
        case .confirmClosing: "Ask before closing with live connections"
        case .copyOnSelect: "Copy text when it is selected"
        case .textEditor: "Edit files with"
        case .hostOrder: "Sort hosts and folders by"
        case .collapseSubfolders: "Collapse subfolders when closing a folder"
        case .newSnippet: "New snippet"
        case .showRecordings: "Show recordings"
        case .recordingRetention: "Delete old recordings"
        case .logVerbosity: "Connection log detail"
        case .keychainCheck: "Check Keychain access"
        case .sharePassphrase: "Share the backup passphrase with my other Macs"
        case .vaultKeyInICloud: "Keep the vault key in iCloud Keychain"
        case .agentSocket: "SSH agent"
        case .dataLocation: "Where your data lives"
        case .migrationBackups: "Migration backups"
        case .eraseAllData: "Erase all data"
        case .optionArrows: "Option-Left and Option-Right jump a word"
        case .version: "Version"
        case .licences: "Licences"
        }
    }

    var tab: SettingsTab {
        switch self {
        case .exportBackup, .clearPassphrase, .automaticBackups: .backup
        case .newIdentity: .identities
        case .importKey, .generateKey: .keys
        case .importKnownHosts: .knownHosts
        case .appAppearance, .defaultTheme, .followAppearance, .customThemes, .font, .fontSize, .cursor, .multilinePaste,
             .remoteClipboard, .scrollback: .appearance
        case .gatePolicy, .reopenWorkspace, .confirmClosing, .copyOnSelect, .textEditor, .hostOrder,
             .collapseSubfolders: .behaviour
        case .newSnippet: .snippets
        case .showRecordings, .recordingRetention: .recordings
        case .logVerbosity: .connection
        case .keychainCheck, .sharePassphrase, .vaultKeyInICloud, .agentSocket, .dataLocation, .migrationBackups,
             .eraseAllData: .advanced
        case .optionArrows: .experimental
        case .version, .licences: .about
        }
    }

    /// Other words people might type for it, beyond its title and category.
    var keywords: [String] {
        switch self {
        case .exportBackup: ["backup", "save", "restore", "cerberusvault", "passphrase", "encrypted", "vault"]
        case .clearPassphrase: ["password", "forget", "keychain", "remove"]
        case .automaticBackups: ["schedule", "folder", "daily", "weekly", "back up now"]
        case .newIdentity: ["login", "username", "user", "password", "credential", "account"]
        case .importKey: ["ssh key", "private key", "id_ed25519", "id_rsa", "pem"]
        case .generateKey: ["ssh key", "new key", "ed25519", "rsa", "ecdsa", "keypair", "passphrase", "authorized_keys", "install"]
        case .importKnownHosts: ["host key", "fingerprint", "trusted", "trust", "revoke"]
        case .appAppearance: ["dark mode", "light mode", "system"]
        case .defaultTheme: ["colour", "color", "scheme", "palette", "terminal"]
        case .followAppearance: ["dark mode", "light mode", "theme", "automatic"]
        case .customThemes: ["theme", "new theme", "iterm2", "itermcolors", "colour", "color", "edit"]
        case .font: ["typeface", "monospaced", "fixed-width", "text"]
        case .fontSize: ["text size", "bigger", "smaller", "zoom", "points"]
        case .cursor: ["block", "bar", "underline", "blink", "caret"]
        case .multilinePaste: ["paste", "confirm", "warn", "newline"]
        case .remoteClipboard: ["OSC 52", "copy", "clipboard", "security"]
        case .scrollback: ["history", "lines", "buffer", "memory"]
        case .gatePolicy: ["security", "biometric", "authentication", "lock", "reveal", "secrets"]
        case .reopenWorkspace: ["restore", "session", "workspace", "launch", "startup", "remember"]
        case .confirmClosing: ["quit", "warn", "confirm", "close"]
        case .copyOnSelect: ["clipboard", "selection", "mouse", "copy"]
        case .textEditor: ["editor", "open files", "sftp", "file tab", "app"]
        case .hostOrder: ["order", "sidebar", "alphabetical", "name", "recent"]
        case .collapseSubfolders: ["folder", "sidebar", "double-click", "close"]
        case .newSnippet: ["snippets", "commands", "macro", "text", "placeholder"]
        case .showRecordings: ["session recordings", "replay", "logs"]
        case .recordingRetention: ["retention", "keep", "days", "size", "megabytes", "delete", "logs"]
        case .logVerbosity: ["verbose", "verbosity", "debug", "logging", "ssh -v", "ssh -vv", "ssh -vvv"]
        case .keychainCheck: ["keychain", "vault key", "access", "diagnose"]
        case .sharePassphrase: ["iCloud", "keychain", "sync", "backup", "passphrase"]
        case .vaultKeyInICloud: ["iCloud", "keychain", "sync", "other macs"]
        case .agentSocket: ["SSH_AUTH_SOCK", "socket", "agent", "1Password", "Secretive"]
        case .dataLocation: ["store", "catalogue", "folder", "finder", "files", "application support"]
        case .migrationBackups: ["migration", "re-migrate", "upgrade", "restore", "copy"]
        case .eraseAllData: ["reset", "delete everything", "wipe", "factory", "fresh install"]
        case .optionArrows: ["word", "alt", "arrow keys", "meta", "experimental"]
        case .version: ["about", "build", "number"]
        case .licences: ["licenses", "license", "acknowledgements", "third-party", "open source", "notice", "Apache"]
        }
    }
}

extension SettingsAnchor {
    /// The settings `text` matches, those whose title matches first, each group in the order of the panes.
    static func matching(_ text: String) -> [SettingsAnchor] {
        allCases.enumerated()
            .compactMap { index, anchor in
                TextSearch.rank(text, title: anchor.title, other: anchor.keywords + [anchor.tab.title])
                    .map { (anchor, rank: $0, index: index) }
            }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map(\.0)
    }
}

extension SettingsTab {
    /// The categories whose name `text` matches.
    static func matching(_ text: String) -> [SettingsTab] {
        allCases.filter { TextSearch.rank(text, title: $0.title) != nil }
    }
}

// MARK: - Jumping to a setting

/// A request to scroll to a setting and highlight it. `serial` makes asking again for the same setting a new request.
struct SettingsJump: Equatable {
    var anchor: SettingsAnchor
    var serial: Int
}

/// Where Settings is: a category, and the setting jumped to in it, if one was. What Back and Forward step through.
struct SettingsLocation: Equatable {
    var tab: SettingsTab
    var anchor: SettingsAnchor?
}

extension EnvironmentValues {
    /// The setting that is highlighted just now, after a jump to it.
    @Entry var settingsHighlight: SettingsAnchor?
}

extension View {
    /// Marks the row of a setting that search can jump to: the window scrolls to it and highlights it briefly.
    func settingsAnchor(_ anchor: SettingsAnchor) -> some View {
        modifier(SettingsAnchorModifier(anchor: anchor))
    }
}

private struct SettingsAnchorModifier: ViewModifier {
    let anchor: SettingsAnchor
    @Environment(\.settingsHighlight) private var highlighted

    func body(content: Content) -> some View {
        content
            .id(anchor)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(highlighted == anchor ? 0.22 : 0))
                    .padding(-6)
                    .allowsHitTesting(false)
            }
    }
}
