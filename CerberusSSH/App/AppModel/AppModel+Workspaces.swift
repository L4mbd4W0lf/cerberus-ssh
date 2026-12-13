import Foundation
import SwiftData
import CerberusModels
import CerberusSSHCore

/// What the workspace editor edits: a copy of a workspace's settings, saved only when the person says so.
struct WorkspaceDraft: Equatable {
    var name = ""
    var hostIDs: [UUID] = []
    var opening = WorkspaceOpening.currentWindowTabs
    var reusesOpenSessions = false
    /// The split saved from a tab, for these hosts in this order. Kept only while the list is unchanged.
    var layout: SavedPaneLayout?
    /// What each host types once connected, by position.
    var startups: [PaneStartup?] = []
    var broadcastsOnOpen = false

    init() {}

    init(_ workspace: SavedWorkspace) {
        name = workspace.name
        hostIDs = workspace.hostIDs
        opening = workspace.opening
        reusesOpenSessions = workspace.reusesOpenSessions
        layout = workspace.layout
        startups = workspace.startups
        broadcastsOnOpen = workspace.broadcastsOnOpen
    }
}

/// Asks a window to show the workspace editor: for `workspace`, or for a new one starting from `draft`.
struct WorkspaceEditorRequest: Identifiable, Equatable {
    let id = UUID()
    let window: UUID
    var workspace: SavedWorkspace?
    var draft: WorkspaceDraft

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// Opening a saved workspace (`SavedWorkspace`): its hosts as a tab each or as the panes of one tab, in the
/// window the person is working in or a new one.
extension AppModel {
    /// Opens `workspace` the way it is set to, or `opening` for this time only (Open As ▸). With `New Window`, the
    /// tabs go in a new terminal window, which `openWindow` opens once they are there.
    ///
    /// A host deleted since, or with nothing to sign in with, is skipped, and so is one that could not be prepared;
    /// in panes, its pane is left out and its neighbour takes the room. With "reuse open sessions", a host that
    /// already has a live session is not opened again: that session stays where it is. What was skipped is said
    /// once, at the end, rather than once a host.
    func open(_ workspace: SavedWorkspace, as opening: WorkspaceOpening? = nil, openWindow: @escaping @MainActor (UUID) -> Void) async {
        guard hostKeyStore != nil, let context else {
            report("The trust store is not ready yet.")
            return
        }
        guard isVaultReady else {
            report("The vault is still unlocking.")
            return
        }
        let opening = opening ?? workspace.opening
        let name = workspace.name
        let everyHost = context.fetchLogged(FetchDescriptor<SSHHost>())
        let hosts = workspace.resolveHosts(Dictionary(everyHost.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
        guard !hosts.isEmpty else {
            report("\(Self.workspaceTitle(name)) has no hosts.")
            return
        }

        let snippets = Dictionary(context.fetchLogged(FetchDescriptor<Snippet>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let startups = workspace.startups
        var deleted = 0
        var skipped: [String] = []
        var reused: [SessionViewModel] = []
        // One per host, in order; nil where nothing was opened for it.
        var made: [SessionViewModel?] = []
        for (position, host) in hosts.enumerated() {
            guard let host else {
                deleted += 1
                made.append(nil)
                continue
            }
            if workspace.reusesOpenSessions, let open = sessions.first(where: { $0.hostID == host.id && !$0.canReconnect }) {
                if !reused.contains(where: { $0.id == open.id }) { reused.append(open) }
                made.append(nil)
                continue
            }
            guard host.hasLogin else {
                skipped.append("\(host.displayLabel) has no identity assigned")
                made.append(nil)
                continue
            }
            do {
                let session = try await makeSession(for: host)
                if let bytes = startups[position]?.bytes(snippets: snippets) { Self.sendOnceConnected(bytes, in: session) }
                made.append(session)
            } catch {
                CerberusLog.caught(error)
                skipped.append("\(host.displayLabel): \(describe(error))")
                made.append(nil)
            }
        }

        let opened = made.compactMap { $0 }
        if let first = opened.first {
            let window = opening.opensNewWindow ? UUID() : (activeWindowID ?? tabs.last?.windowID ?? UUID())
            if opening.opensNewWindow { terminalWindows.insert(window) }
            sessions.append(contentsOf: opened)
            if opening.opensAsPanes {
                // The saved split, less any pane left out; with none saved, the panes that opened, split evenly.
                let layout = workspace.layout?.paneLayout(sessions: made.map { $0?.id })
                    ?? SavedPaneLayout.even(count: opened.count)?.paneLayout(sessions: opened.map(\.id))
                    ?? PaneLayout(leaf: first.id)
                let tab = WorkspaceTab(windowID: window, layout: layout, focusedSessionID: layout.leaves.first ?? first.id, name: name.isEmpty ? nil : name)
                tabs.append(tab)
                selectedTabIDs[window] = tab.id
                if workspace.broadcastsOnOpen, layout.count > 1 { broadcastSets[tab.id] = Set(layout.leaves) }
            } else {
                var firstTab: UUID?
                for session in opened {
                    let tab = WorkspaceTab(windowID: window, layout: PaneLayout(leaf: session.id), focusedSessionID: session.id)
                    tabs.append(tab)
                    firstTab = firstTab ?? tab.id
                }
                selectedTabIDs[window] = firstTab
            }
            if opening.opensNewWindow {
                openWindow(window)
            } else if activeWindowID == nil {
                activeWindowID = window
            }
        } else if let first = reused.first {
            focus(first)
        }

        if let problem = Self.workspaceProblems(name: name, deleted: deleted, skipped: skipped) {
            report(problem)
        } else {
            lastError = nil
        }
        // Side by side, not one after another: each waits on its own server.
        for session in opened { Task { await session.start() } }
    }

    /// Types `bytes` into the session's shell the first time it is ready (after the host's own initial command), and
    /// never again: not on a reconnect, which must not run a command a second time.
    private static func sendOnceConnected(_ bytes: [UInt8], in session: SessionViewModel) {
        final class Once { var done = false }
        let once = Once()
        let previous = session.onConnected
        session.onConnected = { [weak session] in
            previous?()
            guard !once.done, let session else { return }
            once.done = true
            Task {
                do { try await session.connection.send(bytes) } catch {
                    CerberusLog.warning("workspace", "could not send the command on open to \(session.title): \(CerberusLog.describe(error))")
                }
            }
        }
    }

    /// The one message for what was left out, or nil when everything opened.
    static func workspaceProblems(name: String, deleted: Int, skipped: [String]) -> String? {
        var lines = skipped
        if deleted == 1 { lines.insert("1 host has been deleted", at: 0) }
        if deleted > 1 { lines.insert("\(deleted) hosts have been deleted", at: 0) }
        guard !lines.isEmpty else { return nil }
        return "Not everything in \(workspaceTitle(name)) was opened:\n" + lines.map { "• " + $0 }.joined(separator: "\n")
    }

    static func workspaceTitle(_ name: String) -> String { name.isEmpty ? "the workspace" : "“\(name)”" }
}

extension AppModel {
    /// A new workspace made from a terminal tab: its hosts in pane order, opened as Panes with the tab's split (or as
    /// Tabs for a single pane), named after the tab. Nil for a file tab, or a tab whose sessions are all gone.
    func workspaceDraft(fromTab id: UUID) -> WorkspaceDraft? {
        guard let tab = tabs.first(where: { $0.id == id }), tab.files == nil else { return nil }
        let panes = tab.layout.leaves.compactMap(session(withID:))
        guard panes.count == tab.layout.count, !panes.isEmpty else { return nil }
        var draft = WorkspaceDraft()
        draft.hostIDs = panes.map(\.hostID)
        draft.name = tab.name ?? title(of: tab)
        if panes.count > 1 {
            draft.opening = .currentWindowPanes
            draft.layout = SavedPaneLayout(tab.layout)
            draft.broadcastsOnOpen = isBroadcasting(tab: tab.id)
        }
        return draft
    }

    /// Shows the editor for a new workspace made from the tab, in the tab's window.
    func saveTabAsWorkspace(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }), let draft = workspaceDraft(fromTab: id) else { return }
        workspaceEditor = WorkspaceEditorRequest(window: tab.windowID, draft: draft)
    }

    /// Whether the tab can be saved as a workspace: a terminal tab, every pane of it still open.
    func canSaveTabAsWorkspace(_ id: UUID) -> Bool { workspaceDraft(fromTab: id) != nil }
}

extension AppModel {
    /// Every saved workspace, in the sidebar's order, for what has no query of its own (the menu bar). Read again
    /// whenever the catalogue is saved.
    func savedWorkspaces() -> [SavedWorkspace] {
        _ = catalogueRevision
        guard let context else { return [] }
        let descriptor = FetchDescriptor<SavedWorkspace>(sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.createdAt)])
        return context.fetchLogged(descriptor).filter { !$0.isDeleted }
    }
}
