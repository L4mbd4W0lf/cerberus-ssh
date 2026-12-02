import SwiftUI
import AppKit
import CerberusModels
import SwiftData

/// How a host's sessions are doing, as its row shows it: the most advanced state among them.
struct HostStatus: Equatable {
    let symbol: String
    let color: NSColor
    let text: String

    var isIdle: Bool { text == "idle" }

    /// By meaning: two colours made from the same asset are different objects.
    static func == (a: HostStatus, b: HostStatus) -> Bool { a.text == b.text }

    init(sessions: [SessionViewModel]) {
        if sessions.contains(where: \.isLive) {
            (symbol, color, text) = ("checkmark.circle.fill", NSColor(Color.statusGood), "connected")
        } else if sessions.contains(where: { $0.reconnectIn != nil }) {
            (symbol, color, text) = ("arrow.triangle.2.circlepath", NSColor(Color.statusWarning), "reconnecting")
        } else if sessions.contains(where: { if case .disconnected(let r) = $0.state { r.isFatal } else { false } }) {
            (symbol, color, text) = ("xmark.octagon.fill", NSColor(Color.statusBad), "failed")
        } else if sessions.contains(where: { !$0.canReconnect }) {
            (symbol, color, text) = ("circle.dotted", NSColor(Color.statusWarning), "connecting")
        } else if !sessions.isEmpty {
            (symbol, color, text) = ("minus.circle.fill", .secondaryLabelColor, "disconnected")
        } else {
            (symbol, color, text) = ("circle", .tertiaryLabelColor, "idle")
        }
    }

    /// The generic server icon takes the colour of the state, and stays neutral when idle or disconnected.
    var tintsServerIcon: Bool { text != "idle" && text != "disconnected" }
}

/// One row of the host browser, as values: the AppKit side never holds a model object, since reading one the store
/// has deleted crashes, and values can be compared to find what changed.
struct HostBrowserRow: Equatable {
    enum Kind: Equatable { case folder, host }

    /// The node's ``TreeNode/rowID``: the host's id for a host, the folder's for a folder. What the sidebar selects.
    let id: UUID
    let kind: Kind
    /// The name shown.
    var title: String
    /// What an inline rename starts from: the folder's name, or the host's own name (which may be empty).
    var editableName: String
    /// A folder's own (or inherited) colour, shown in its icon. A host carries its folder's, for its accessibility
    /// label only.
    var color: NodeColor?
    var os: OperatingSystem?
    var status: HostStatus?
    var tooltip: String
    var accessibilityLabel: String
    var children: [HostBrowserRow] = []

    var isFolder: Bool { kind == .folder }

    /// The row without its children, to tell whether the row itself needs drawing again.
    var content: HostBrowserRow {
        var copy = self
        copy.children = []
        return copy
    }

    static func folder(_ node: TreeNode, children: [HostBrowserRow]) -> HostBrowserRow {
        HostBrowserRow(
            id: node.id, kind: .folder, title: node.name, editableName: node.name, color: node.effectiveColor,
            tooltip: node.name, accessibilityLabel: node.name, children: children
        )
    }

    static func host(_ host: SSHHost, sessions: [SessionViewModel]) -> HostBrowserRow {
        let status = HostStatus(sessions: sessions)
        let color = host.effectiveColor
        return HostBrowserRow(
            id: host.id, kind: .host, title: host.displayLabel, editableName: host.name, color: color,
            os: host.detectedOS, status: status, tooltip: host.sidebarTooltip,
            accessibilityLabel: "\(host.displayLabel), \(status.text)"
                + (color.map { ", \($0.displayName.lowercased()) folder" } ?? "")
        )
    }

    /// The Hosts tab's rows, from the tree. Nodes and hosts deleted but not yet gone from the query are left out:
    /// every row is built at once, and reading one of them traps.
    static func tree(_ rows: [NodeTree.Row], sessions: [UUID: [SessionViewModel]]) -> [HostBrowserRow] {
        rows.compactMap { row in
            guard row.node.isLive else { return nil }
            if let host = row.node.host {
                return host.isLive ? .host(host, sessions: sessions[host.id] ?? []) : nil
            }
            return .folder(row.node, children: tree(row.children, sessions: sessions))
        }
    }
}

extension PersistentModel {
    /// Not deleted, and still in a context: safe for a row to read.
    var isLive: Bool { !isDeleted && modelContext != nil }
}

extension SSHHost {
    /// The row's tooltip: where it connects to, its tags, and whether it is a favourite.
    var sidebarTooltip: String {
        let user = loginUsername ?? ""
        let authority = user.isEmpty ? hostname : "\(user)@\(hostname)"
        let withPort = port == 22 ? authority : "\(authority):\(port)"
        let tagged = tags.isEmpty ? withPort : withPort + "  " + tags.map { "#\($0)" }.joined(separator: " ")
        return isFavourite ? tagged + "\nFavourite" : tagged
    }
}

/// Where a dragged row is dropped, in Custom Order.
enum HostBrowserDrop: Equatable {
    case above(UUID)
    case below(UUID)
    case inside(UUID)
    case topLevelEnd
}

/// What the host browser asks of the view around it.
struct HostBrowserActions {
    /// Double click or ↩ on hosts: connect them.
    var connect: ([UUID]) -> Void = { _ in }
    /// The context menu for these rows (the clicked one, or the selection it is part of; none below the rows).
    var menu: (Set<UUID>) -> [NSMenuItem] = { _ in [] }
    /// Inline rename of a host or folder.
    var rename: (UUID, String) -> Void = { _, _ in }
    /// Rows dragged into a new place (Custom Order only).
    var drop: ([UUID], HostBrowserDrop) -> Void = { _, _ in }
}

/// The host and folder list of the sidebar: an AppKit outline view, which ``HostBrowserController`` drives, in the
/// manner of a file browser. Folders open and close with their triangles and keep that state; rows rename in place
/// after a slow second click; in Custom Order rows are dragged into place.
struct HostBrowser: NSViewRepresentable {
    let rows: [HostBrowserRow]
    @Binding var selection: Set<UUID>
    /// Which folders are closed. Nil shows every folder open and does not save changes (while filtering).
    var collapsed: Binding<Set<UUID>>?
    /// Closing a folder closes the folders inside it too (Settings ▸ Behaviour).
    var collapsesSubfolders = true
    var allowsReordering = false
    /// Set when the keyboard was in the sidebar before a tab switch: the new list takes it.
    @Binding var restoresFocus: Bool
    var actions: HostBrowserActions

    func makeCoordinator() -> HostBrowserController { HostBrowserController() }

    func makeNSView(context: Context) -> NSScrollView {
        let controller = context.coordinator
        let scrollView = NSScrollView()
        scrollView.documentView = controller.outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        update(controller)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        update(context.coordinator)
    }

    private func update(_ controller: HostBrowserController) {
        controller.actions = actions
        controller.onSelectionChange = { ids in if selection != ids { selection = ids } }
        controller.onCollapsedChange = collapsed.map { binding in { binding.wrappedValue = $0 } }
        controller.collapsesSubfolders = collapsesSubfolders
        controller.allowsReordering = allowsReordering
        controller.update(rows: rows, collapsed: collapsed?.wrappedValue, selection: selection)
        if restoresFocus {
            controller.takeKeyboardFocusWhenShown { restoresFocus = false }
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: HostBrowserController) {
        coordinator.invalidate()
    }
}
