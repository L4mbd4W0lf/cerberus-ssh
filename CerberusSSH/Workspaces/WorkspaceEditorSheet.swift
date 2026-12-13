import SwiftUI
import SwiftData
import CerberusModels

/// Makes or edits a saved workspace: its name, its hosts (added from a picker, removed, dragged into order), how it
/// opens, and what to do with a host that is already connected. Nothing is saved until Save.
struct WorkspaceEditorSheet: View {
    let request: WorkspaceEditorRequest

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query private var hosts: [SSHHost]
    @Query private var workspaces: [SavedWorkspace]
    @Query(sort: \Snippet.title) private var snippets: [Snippet]

    @State private var draft = WorkspaceDraft()
    /// The hosts as rows: an id of their own, since a host can be in the list twice.
    @State private var entries: [Entry] = []
    @State private var isPicking = false
    @State private var started = false

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let hostID: UUID
        /// What it types once connected; carried with the host when it is dragged to another place.
        var startup: PaneStartup?
    }

    private var isNew: Bool { request.workspace == nil }
    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespaces) }
    private var canSave: Bool { !trimmedName.isEmpty && !entries.isEmpty }

    private var hostsByID: [UUID: SSHHost] {
        Dictionary(hosts.filter { !$0.isDeleted && $0.modelContext != nil }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The saved split still fits only the list it was saved with.
    private var keepsLayout: Bool { draft.layout != nil && entries.map(\.hostID) == draft.hostIDs }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Workspace" : "Edit Workspace").font(.title3.bold())

            TextField("Name", text: $draft.name)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("workspace-editor-name")

            hostList

            Picker("Opens in", selection: $draft.opening) {
                ForEach(WorkspaceOpening.allCases, id: \.self) { opening in
                    Text(opening.title).tag(opening)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("workspace-editor-opening")

            Picker("When a host is already connected", selection: $draft.reusesOpenSessions) {
                Text("Open another session").tag(false)
                Text("Use the open session").tag(true)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("workspace-editor-reuse")

            if draft.opening.opensAsPanes {
                Toggle("Start with broadcast on, every pane ticked", isOn: $draft.broadcastsOnOpen)
                    .accessibilityIdentifier("workspace-editor-broadcast")
                Text(layoutNote)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workspace-editor-layout-note")
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Create" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .accessibilityIdentifier("workspace-editor-save")
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            guard !started else { return }
            started = true
            draft = request.workspace.map(WorkspaceDraft.init) ?? request.draft
            let startups = draft.startups
            entries = draft.hostIDs.enumerated().map { index, id in
                Entry(hostID: id, startup: startups.indices.contains(index) ? startups[index] : nil)
            }
        }
    }

    private var layoutNote: String {
        if keepsLayout { return "Its panes are split as they were in the tab it was saved from." }
        if draft.layout != nil { return "The hosts have changed, so the panes will be split evenly." }
        return "The panes are split evenly."
    }

    // MARK: Hosts

    private var hostList: some View {
        let byID = hostsByID
        return VStack(alignment: .leading, spacing: 6) {
            Text("Hosts").font(.subheadline.weight(.medium))
            List {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    VStack(alignment: .leading, spacing: 4) {
                        hostRow(entry, host: byID[entry.hostID], position: index + 1)
                        startupRow(entry, position: index + 1)
                    }
                    .padding(.vertical, 2)
                }
                .onMove { entries.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: 220)
            .overlay {
                if entries.isEmpty {
                    Text("No hosts yet").foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("workspace-editor-hosts")
            HStack {
                Button("Add Host…", systemImage: "plus") { isPicking = true }
                    .accessibilityIdentifier("workspace-editor-add-host")
                    .popover(isPresented: $isPicking, arrowEdge: .bottom) {
                        HostPicker(hosts: byID.values.sorted(by: Self.byLabel)) { host in
                            entries.append(Entry(hostID: host.id, startup: nil))
                        }
                    }
                Spacer()
                Text("Drag to change the order.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func hostRow(_ entry: Entry, host: SSHHost?, position: Int) -> some View {
        HStack(spacing: 8) {
            Text("\(position)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 18, alignment: .trailing)
            if let host {
                if let color = host.effectiveColor { NodeColorMark(color: color) }
                Text(host.displayLabel).lineLimit(1)
                if !host.folderPath.isEmpty {
                    Text(host.folderPath.joined(separator: " ▸ ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            } else {
                Label("A host that has been deleted", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.statusWarning)
                    .help("It is skipped when the workspace opens. Remove it, or leave it.")
            }
            Spacer(minLength: 4)
            Button {
                entries.removeAll { $0.id == entry.id }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove from the workspace")
            .accessibilityLabel("Remove \(host?.displayLabel ?? "deleted host")")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace-editor-host-\(host?.displayLabel ?? "missing")")
    }

    /// What the host types once connected: a command typed here, or a snippet chosen from the menu.
    private func startupRow(_ entry: Entry, position: Int) -> some View {
        let binding = Binding<PaneStartup?>(
            get: { entries.first { $0.id == entry.id }?.startup },
            set: { value in
                if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index].startup = value }
            }
        )
        return HStack(spacing: 6) {
            Spacer().frame(width: 18)
            if case .snippet(let id) = entry.startup {
                let snippet = snippets.first { $0.id == id && !$0.isDeleted }
                Label(snippet.map { "Snippet: \($0.title)" } ?? "A snippet that has been deleted", systemImage: "text.badge.plus")
                    .font(.caption)
                    .foregroundStyle(snippet == nil ? Color.statusWarning : Color.secondary)
                Spacer(minLength: 4)
                Button { binding.wrappedValue = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Send nothing on open")
                    .accessibilityLabel("Remove the snippet")
            } else {
                TextField("Command once connected (optional)", text: Binding(
                    get: { if case .command(let text) = entry.startup { text } else { "" } },
                    set: { binding.wrappedValue = $0.isEmpty ? nil : .command($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .accessibilityIdentifier("workspace-editor-command-\(position)")
                if !snippets.isEmpty {
                    Menu {
                        ForEach(snippets.filter { !$0.isDeleted }, id: \.id) { snippet in
                            Button(snippet.title) { binding.wrappedValue = .snippet(snippet.id) }
                        }
                    } label: {
                        Image(systemName: "text.badge.plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Send a snippet instead")
                    .accessibilityLabel("Choose a snippet")
                    .accessibilityIdentifier("workspace-editor-snippet-\(position)")
                }
            }
        }
        .help("Typed once, when the shell is ready; never again on a reconnect.")
    }

    private static func byLabel(_ a: SSHHost, _ b: SSHHost) -> Bool {
        let comparison = a.displayLabel.localizedStandardCompare(b.displayLabel)
        return comparison == .orderedSame ? a.id.uuidString < b.id.uuidString : comparison == .orderedAscending
    }

    // MARK: Saving

    private func save() {
        guard canSave else { return }
        let hostIDs = entries.map(\.hostID)
        let startups = entries.map(\.startup)
        let layout = keepsLayout ? draft.layout : nil
        let broadcasts = draft.opening.opensAsPanes && draft.broadcastsOnOpen
        if let workspace = request.workspace {
            workspace.name = trimmedName
            workspace.setHosts(hostIDs, startups: startups)
            workspace.opening = draft.opening
            workspace.reusesOpenSessions = draft.reusesOpenSessions
            workspace.broadcastsOnOpen = broadcasts
            // A layout the editor started with goes when the hosts change (`setHosts` drops it); none is added here.
            if layout == nil { workspace.layoutData = nil }
        } else {
            let live = workspaces.filter { !$0.isDeleted && $0.modelContext != nil }
            modelContext.insert(SavedWorkspace(
                name: trimmedName, hostIDs: hostIDs, opening: draft.opening, reusesOpenSessions: draft.reusesOpenSessions,
                layout: layout, startups: startups, broadcastsOnOpen: broadcasts, sortOrder: (live.map(\.sortOrder).max() ?? -1) + 1
            ))
        }
        modelContext.saveLogged()
        dismiss()
    }
}

/// Chooses a host to add: a search field over every host, by name, address or folder.
private struct HostPicker: View {
    let hosts: [SSHHost]
    let onPick: (SSHHost) -> Void

    @State private var query = ""

    private var shown: [SSHHost] {
        let parsed = SidebarSearch.parse(query)
        guard !parsed.isEmpty else { return hosts }
        return hosts.filter { host in
            SidebarSearch.matches(parsed, .init(
                name: host.displayLabel, hostname: host.hostname, username: host.loginUsername ?? "",
                folderPath: host.folderPath, tags: host.tags, notes: host.notes ?? ""
            ))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search hosts", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("workspace-host-picker-search")
            List(shown, id: \.id) { host in
                Button {
                    onPick(host)
                } label: {
                    HStack {
                        if let color = host.effectiveColor { NodeColorMark(color: color) }
                        Text(host.displayLabel)
                        Spacer()
                        Text(host.hostname).font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("workspace-host-picker-\(host.displayLabel)")
            }
            .listStyle(.plain)
            .overlay { if shown.isEmpty { Text("No matching hosts").foregroundStyle(.secondary) } }
            Text("Each click adds the host once more.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 320, height: 300)
    }
}
