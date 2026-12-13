import Foundation
import SwiftData
import CerberusModels
import CerberusSSHCore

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

        var deleted = 0
        var skipped: [String] = []
        var reused: [SessionViewModel] = []
        // One per host, in order; nil where nothing was opened for it.
        var made: [SessionViewModel?] = []
        for host in hosts {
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
                made.append(try await makeSession(for: host))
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
