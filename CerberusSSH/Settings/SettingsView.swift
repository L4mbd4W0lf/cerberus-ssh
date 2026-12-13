import CerberusModels
import CerberusTerminal
import CerberusVault
import SwiftData
import SwiftUI

/// The Settings window (⌘,, see ``SettingsWindowController``): a sidebar of categories beside the one chosen. Backup
/// and import, the identity list, the trust store, connection logging, and a reset. Everything that weakens trust or
/// reveals a secret sits behind the biometric gate.
///
/// The Settings categories, so the app can open the window on a particular one.
enum SettingsTab: String, CaseIterable, Identifiable, Equatable {
    case backup, identities, keys, knownHosts, appearance, behaviour, snippets,
        recordings, connection, advanced, experimental, about

    var id: Self { self }

    var title: String {
        switch self {
        case .backup: "Backup"
        case .identities: "Identities"
        case .keys: "Keys"
        case .knownHosts: "Known Hosts"
        case .appearance: "Appearance"
        case .behaviour: "Behaviour"
        case .snippets: "Snippets"
        case .recordings: "Recordings"
        case .connection: "Connection"
        case .advanced: "Advanced"
        case .experimental: "Experimental"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .backup: "externaldrive"
        case .identities: "person.badge.key"
        case .keys: "key"
        case .knownHosts: "checkmark.shield"
        case .appearance: "paintpalette"
        case .behaviour: "switch.2"
        case .snippets: "text.badge.plus"
        case .recordings: "record.circle"
        case .connection: "network"
        case .advanced: "gearshape.2"
        case .experimental: "flask"
        case .about: "info.circle"
        }
    }
}

/// The Settings sidebar: the categories, one always chosen. Hosted in the Settings window's split view
/// (``SettingsWindowController``).
struct SettingsSidebar: View {
    @Environment(AppModel.self) private var app
    let focus: SettingsSidebarFocus
    @FocusState private var sidebarFocused: Bool

    /// The list wants an optional selection; there is always one category chosen.
    private var selection: Binding<SettingsTab?> {
        Binding(
            get: { app.settingsTab },
            set: { if let tab = $0 { app.settingsTab = tab } }
        )
    }

    var body: some View {
        List(SettingsTab.allCases, selection: selection) { tab in
            Label(tab.title, systemImage: tab.symbol)
                .tag(tab)
                .accessibilityIdentifier("settings-tab-\(tab.rawValue)")
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .focused($sidebarFocused)
        // After the window has given the pane the keyboard, which it does once it is shown.
        .task { await Task.yield(); sidebarFocused = true }
        .onChange(of: focus.requests) { Task { await Task.yield(); sidebarFocused = true } }
    }
}

/// The pane for the chosen Settings category. Hosted in the Settings window's split view.
struct SettingsDetail: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        pane(app.settingsTab)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func pane(_ tab: SettingsTab) -> some View {
        switch tab {
        case .backup: BackupSettings()
        case .identities: IdentitiesSettings()
        case .keys: KeysSettings()
        case .knownHosts: KnownHostsSettings()
        case .appearance: AppearanceSettings()
        case .behaviour: BehaviourSettingsView()
        case .snippets: SnippetsSettings()
        case .recordings: RecordingsSettings()
        case .connection: ConnectionSettings()
        case .advanced: AdvancedSettings()
        case .experimental: ExperimentalSettingsView()
        case .about: AboutSettings()
        }
    }
}
