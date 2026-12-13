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

/// The Settings sidebar: a search field above the categories, one always chosen. While there is text in the field the
/// list shows what matches it instead: categories by name, and settings (``SettingsAnchor``) by name, by the words people
/// might use for them, or by their category. Hosted in the Settings window's split view (``SettingsWindowController``).
struct SettingsSidebar: View {
    @Environment(AppModel.self) private var app
    let focus: SettingsSidebarFocus

    private enum Field: Hashable { case search, list }
    @FocusState private var focused: Field?

    /// What a row of the sidebar opens.
    private enum Row: Hashable {
        case category(SettingsTab)
        case setting(SettingsAnchor)
    }

    private var query: String { app.settingsSearch.trimmingCharacters(in: .whitespaces) }
    private var matchingTabs: [SettingsTab] { SettingsTab.matching(query) }
    private var matchingSettings: [SettingsAnchor] { SettingsAnchor.matching(query) }

    /// The row for where Settings is: the setting jumped to, when it is listed, or else the category.
    private var selection: Binding<Row?> {
        Binding(
            get: {
                let location = app.settingsLocation
                if let anchor = location.anchor, !query.isEmpty, matchingSettings.contains(anchor) { return .setting(anchor) }
                return .category(location.tab)
            },
            set: { row in
                switch row {
                case .category(let tab): app.chooseSettingsTab(tab)
                case .setting(let anchor): app.jumpToSetting(anchor)
                case nil: break
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 8) {
            searchField
                .padding(.horizontal, 10)
            List(selection: selection) {
                if query.isEmpty {
                    categories(SettingsTab.allCases)
                } else if matchingTabs.isEmpty && matchingSettings.isEmpty {
                    Text("No results for “\(query)”")
                        .font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-search-empty")
                    Section("Categories") { categories(SettingsTab.allCases) }
                } else {
                    if !matchingTabs.isEmpty {
                        Section("Categories") { categories(matchingTabs) }
                    }
                    if !matchingSettings.isEmpty {
                        Section("Settings") { settings(matchingSettings) }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .focused($focused, equals: .list)
        }
        // After the window has given the pane the keyboard, which it does once it is shown.
        .task { await Task.yield(); focused = .list }
        .onChange(of: focus.requests) { Task { await Task.yield(); focused = .list } }
        .onChange(of: focus.searchRequests) { focused = .search }
    }

    private func categories(_ tabs: [SettingsTab]) -> some View {
        ForEach(tabs) { tab in
            Label(tab.title, systemImage: tab.symbol)
                .tag(Row.category(tab))
                .accessibilityIdentifier("settings-tab-\(tab.rawValue)")
        }
    }

    private func settings(_ anchors: [SettingsAnchor]) -> some View {
        ForEach(anchors) { anchor in
            VStack(alignment: .leading, spacing: 1) {
                Text(anchor.title).lineLimit(2)
                Text(anchor.tab.title).font(.caption).foregroundStyle(.secondary)
            }
            .tag(Row.setting(anchor))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings-result-\(anchor.rawValue)")
        }
    }

    /// A plain field, as in the main window's sidebar, rather than `.searchable`: Settings is not a SwiftUI split view
    /// for that to put a field in, and ⌘F reaches this one through the window (``SettingsWindow``).
    private var searchField: some View {
        @Bindable var app = app
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search", text: $app.settingsSearch)
                .textFieldStyle(.plain)
                .lineLimit(1)
                .autocorrectionDisabled()
                .focused($focused, equals: .search)
                .onSubmit(openFirstResult)
                .onKeyPress(.escape) {
                    guard !app.settingsSearch.isEmpty else { return .ignored }
                    app.settingsSearch = ""
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    focused = .list
                    return .handled
                }
                .accessibilityLabel("Search Settings")
                .accessibilityIdentifier("settings-search")
            if !app.settingsSearch.isEmpty {
                Button { app.settingsSearch = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Clear the search")
                    .accessibilityLabel("Clear the search")
                    .accessibilityIdentifier("settings-search-clear")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .glassEffect(.regular, in: .capsule)
        .help("Search the settings (\(AppShortcut.find.display))")
    }

    /// Return in the field opens the first setting found, or else the first category.
    private func openFirstResult() {
        if let anchor = matchingSettings.first {
            app.jumpToSetting(anchor)
        } else if let tab = matchingTabs.first {
            app.chooseSettingsTab(tab)
        }
    }
}

/// The pane for the chosen Settings category. Hosted in the Settings window's split view. When a setting has been
/// jumped to (``AppModel/settingsJump``), the pane is scrolled to it and it is highlighted for a moment.
struct SettingsDetail: View {
    @Environment(AppModel.self) private var app
    @State private var highlighted: SettingsAnchor?

    /// Changes when there is something new to scroll to: another category, or another jump.
    private struct JumpKey: Equatable {
        var tab: SettingsTab
        var jump: SettingsJump?
    }

    var body: some View {
        ScrollViewReader { proxy in
            pane(app.settingsTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.settingsHighlight, highlighted)
                .task(id: JumpKey(tab: app.settingsTab, jump: app.settingsJump)) { await reveal(using: proxy) }
        }
    }

    private func reveal(using proxy: ScrollViewProxy) async {
        highlighted = nil
        guard let jump = app.settingsJump, jump.anchor.tab == app.settingsTab else { return }
        // A pane that has just been switched to lays its rows out first.
        do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        withAnimation { proxy.scrollTo(jump.anchor, anchor: .center) }
        withAnimation(.easeIn(duration: 0.15)) { highlighted = jump.anchor }
        do { try await Task.sleep(for: .seconds(1.6)) } catch { highlighted = nil; return }
        withAnimation(.easeOut(duration: 0.5)) { highlighted = nil }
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
