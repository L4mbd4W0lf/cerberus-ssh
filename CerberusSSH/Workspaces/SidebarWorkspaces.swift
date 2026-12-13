import SwiftUI
import SwiftData
import CerberusModels

extension WorkspaceOpening {
    /// As the menus and the editor name it.
    var title: String {
        switch self {
        case .currentWindowTabs: "Current Window + Tabs"
        case .currentWindowPanes: "Current Window + Panes"
        case .newWindowTabs: "New Window + Tabs"
        case .newWindowPanes: "New Window + Panes"
        }
    }

    var symbol: String {
        switch (opensNewWindow, opensAsPanes) {
        case (false, false): "rectangle.stack"
        case (false, true): "rectangle.split.2x1"
        case (true, false): "macwindow.on.rectangle"
        case (true, true): "macwindow.badge.plus"
        }
    }
}

/// The sidebar's Workspaces tab: every saved workspace, by name, with how many hosts it has and the colours of their
/// folders. A double-click, or Return, opens the selected ones the way each is set to; the context menu can open one
/// another way for this time only.
struct SidebarWorkspaceList: View {
    @Binding var selection: Set<UUID>
    @Binding var restoresFocus: Bool

    @Environment(\.modelContext) private var modelContext
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.windowID) private var windowID

    @Query(sort: [SortDescriptor(\SavedWorkspace.sortOrder), SortDescriptor(\SavedWorkspace.createdAt)])
    private var stored: [SavedWorkspace]
    @Query private var hosts: [SSHHost]

    @State private var renaming: SavedWorkspace?
    @State private var pendingDeletion: [SavedWorkspace] = []

    /// The query can lag behind a delete (Erase All Data, say), and reading a model that is gone crashes.
    private var workspaces: [SavedWorkspace] { stored.filter { !$0.isDeleted && $0.modelContext != nil } }

    private var hostsByID: [UUID: SSHHost] {
        Dictionary(hosts.filter { !$0.isDeleted && $0.modelContext != nil }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let byID = hostsByID
        List(selection: $selection) {
            ForEach(workspaces, id: \.id) { workspace in
                row(workspace, hosts: workspace.resolveHosts(byID))
                    .tag(workspace.id)
            }
        }
        .listStyle(.sidebar)
        .environment(\.sidebarRowSize, .small)
        .accessibilityIdentifier("workspace-list")
        .background(SidebarMarker(restoreKeyboardFocus: $restoresFocus))
        .contextMenu(forSelectionType: UUID.self) { ids in
            menu(for: chosen(ids))
        } primaryAction: { ids in
            open(chosen(ids))
        }
        .onKeyPress(.return) {
            let selected = chosen(selection)
            guard !selected.isEmpty else { return .ignored }
            open(selected)
            return .handled
        }
        .overlay {
            if workspaces.isEmpty {
                ContentUnavailableView {
                    Label("No Workspaces", systemImage: "square.stack.3d.up")
                } description: {
                    Text("A workspace is a set of hosts that opens together with a double-click. Make one with the + button, or right-click a tab and choose Save as Workspace.")
                } actions: {
                    Button("New Workspace…", systemImage: "plus", action: newWorkspace)
                        .accessibilityIdentifier("workspace-empty-new")
                }
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
        .sheet(item: $renaming) { RenameWorkspaceSheet(workspace: $0) }
        .confirmationDialog(
            pendingDeletion.count == 1 ? "Delete this workspace?" : "Delete \(pendingDeletion.count) workspaces?",
            isPresented: Binding(get: { !pendingDeletion.isEmpty }, set: { if !$0 { pendingDeletion = [] } })
        ) {
            Button(pendingDeletion.count == 1 ? "Delete \(pendingDeletion[0].name)" : "Delete \(pendingDeletion.count) Workspaces", role: .destructive) {
                delete(pendingDeletion)
            }
            .accessibilityIdentifier("workspace-delete-confirm")
        } message: {
            Text("Only the workspace is deleted: its hosts stay, and so do sessions that are open.")
        }
        .onChange(of: workspaces.map(\.id)) { _, ids in selection.formIntersection(ids) }
    }

    private func chosen(_ ids: Set<UUID>) -> [SavedWorkspace] { workspaces.filter { ids.contains($0.id) } }

    // MARK: Rows

    /// The list dims the name when the window is inactive, so the caption dims a step further to stay below it.
    private var captionStyle: Color {
        activeState == .inactive ? Color(nsColor: .tertiaryLabelColor) : Color.secondary
    }

    private func row(_ workspace: SavedWorkspace, hosts: [SSHHost?]) -> some View {
        let colors = Self.colors(of: hosts)
        let caption = Self.caption(hosts: hosts, opening: workspace.opening)
        return HStack(spacing: 8) {
            Image(systemName: workspace.opening.symbol)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(workspace.name.isEmpty ? "Untitled" : workspace.name)
                    .font(.callout).lineLimit(1).truncationMode(.middle)
                Text(caption)
                    .font(.caption2).foregroundStyle(captionStyle).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if !colors.isEmpty { NodeColorMark(colors: colors) }
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .help("Double-click to open: \(workspace.opening.title)")
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("workspace-row-\(workspace.name)")
    }

    /// The folder colours of its hosts, each once, in the hosts' order.
    static func colors(of hosts: [SSHHost?]) -> [NodeColor] {
        var seen: [NodeColor] = []
        for case let host? in hosts {
            if let color = host.effectiveColor, !seen.contains(color) { seen.append(color) }
        }
        return seen
    }

    /// "3 hosts · Tabs", with any that have been deleted counted.
    static func caption(hosts: [SSHHost?], opening: WorkspaceOpening) -> String {
        let missing = hosts.filter { $0 == nil }.count
        var text = hosts.count == 1 ? "1 host" : "\(hosts.count) hosts"
        if missing > 0 { text += ", \(missing) missing" }
        return text + " · " + (opening.opensAsPanes ? "Panes" : "Tabs") + (opening.opensNewWindow ? ", new window" : "")
    }

    // MARK: Menu

    @ViewBuilder
    private func menu(for chosen: [SavedWorkspace]) -> some View {
        if chosen.count == 1, let workspace = chosen.first {
            Group {
                Button("Open", systemImage: "play.fill") { open([workspace]) }
                Menu("Open As", systemImage: "rectangle.stack") {
                    ForEach(WorkspaceOpening.allCases.filter { $0 != workspace.opening }, id: \.self) { opening in
                        Button(opening.title, systemImage: opening.symbol) { open([workspace], as: opening) }
                    }
                }
                Divider()
                Button("Edit…", systemImage: "pencil") { edit(workspace) }
                Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(workspace) }
                Button("Rename…", systemImage: "pencil") { renaming = workspace }
                Divider()
                Button("Delete…", systemImage: "trash", role: .destructive) { pendingDeletion = [workspace] }
            }
            .labelStyle(.titleAndIcon)
        } else if chosen.count > 1 {
            Group {
                Button("Open \(chosen.count) Workspaces", systemImage: "play.fill") { open(chosen) }
                Divider()
                Button("Delete \(chosen.count) Workspaces…", systemImage: "trash", role: .destructive) { pendingDeletion = chosen }
            }
            .labelStyle(.titleAndIcon)
        }
    }

    // MARK: Actions

    private func open(_ chosen: [SavedWorkspace], as opening: WorkspaceOpening? = nil) {
        let opens = openWindow
        Task {
            for workspace in chosen {
                await app.open(workspace, as: opening) { opens(value: $0) }
            }
        }
    }

    /// The round + at the bottom, as in the Hosts tab.
    private var bottomBar: some View {
        Button(action: newWorkspace) {
            Image(systemName: "plus")
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(activeState == .inactive ? 0.45 : 1)
        .glassEffect(.regular.interactive(), in: .circle)
        .help("New workspace")
        .accessibilityLabel("New workspace")
        .accessibilityIdentifier("workspace-add")
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func newWorkspace() {
        app.workspaceEditor = WorkspaceEditorRequest(window: windowID, draft: WorkspaceDraft())
    }

    private func edit(_ workspace: SavedWorkspace) {
        app.workspaceEditor = WorkspaceEditorRequest(window: windowID, workspace: workspace, draft: WorkspaceDraft(workspace))
    }

    private func duplicate(_ original: SavedWorkspace) {
        let copy = SavedWorkspace(
            name: CopyName.of(original.name, among: workspaces.map(\.name)),
            hostIDs: original.hostIDs, opening: original.opening, reusesOpenSessions: original.reusesOpenSessions,
            layout: original.layout, startups: original.startups, broadcastsOnOpen: original.broadcastsOnOpen, sortOrder: (workspaces.map(\.sortOrder).max() ?? 0) + 1
        )
        modelContext.insert(copy)
        modelContext.saveLogged()
        selection = [copy.id]
    }

    private func delete(_ doomed: [SavedWorkspace]) {
        for workspace in doomed {
            selection.remove(workspace.id)
            modelContext.delete(workspace)
        }
        pendingDeletion = []
        modelContext.saveLogged()
    }
}

/// Renames a workspace, as the folder editor renames a folder.
struct RenameWorkspaceSheet: View {
    let workspace: SavedWorkspace

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Workspace").font(.title3.bold())
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
                .accessibilityIdentifier("workspace-rename-field")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { name = workspace.name }
    }

    private func save() {
        guard !trimmed.isEmpty else { return }
        if trimmed != workspace.name {
            workspace.name = trimmed
            modelContext.saveLogged()
        }
        dismiss()
    }
}
