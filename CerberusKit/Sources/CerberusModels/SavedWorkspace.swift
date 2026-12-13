import Foundation
import SwiftData

// MARK: - SavedWorkspace

/// A saved set of hosts that opens together: what the person calls a Workspace. Named `SavedWorkspace` in the code
/// because "workspace" there already means the main window and its tabs (`WorkspaceTab`).
///
/// Hosts are kept by id, in order, so renaming or moving a host keeps it in the workspace. A host deleted since is
/// left in the list (the editor shows it as missing) and skipped when the workspace opens. The same host may be in
/// the list more than once, for two panes on one server.
@Model
public final class SavedWorkspace {
    public var id: UUID = UUID()
    public var name: String = ""
    /// The hosts, by ``SSHHost/id``, in the order they open (tab order, or pane order).
    public var hostIDs: [UUID] = []
    /// How a double-click opens it: a ``WorkspaceOpening`` raw value, stored as text so a newer app's value does not
    /// break an older one's store.
    public var openingRawValue: String = WorkspaceOpening.currentWindowTabs.rawValue
    /// When a host already has a session open: true goes to that session, false (the default) opens another.
    public var reusesOpenSessions: Bool = false
    /// How the panes are split when it opens as panes: a ``SavedPaneLayout`` as JSON, whose panes are positions in
    /// ``hostIDs``. Nil, or one that no longer fits the hosts, means the panes are split evenly.
    public var layoutData: Data?
    /// What to type in each host's pane once it has connected: a ``PaneStartup`` (or none) for each position in
    /// ``hostIDs``, as JSON. Sent once, never on a reconnect.
    public var startupData: Data?
    /// Opened as panes, it starts with broadcast on and every pane ticked.
    public var broadcastsOnOpen: Bool = false
    /// Its place in the sidebar's list (0, 1, 2…).
    public var sortOrder: Int = 0
    public var createdAt: Date = Date()

    public init(
        id: UUID = UUID(),
        name: String = "",
        hostIDs: [UUID] = [],
        opening: WorkspaceOpening = .currentWindowTabs,
        reusesOpenSessions: Bool = false,
        layout: SavedPaneLayout? = nil,
        startups: [PaneStartup?] = [],
        broadcastsOnOpen: Bool = false,
        sortOrder: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.hostIDs = hostIDs
        self.openingRawValue = opening.rawValue
        self.reusesOpenSessions = reusesOpenSessions
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.broadcastsOnOpen = broadcastsOnOpen
        self.layout = layout
        self.startups = startups
    }

    public var opening: WorkspaceOpening {
        get { WorkspaceOpening(rawValue: openingRawValue) ?? .currentWindowTabs }
        set { openingRawValue = newValue.rawValue }
    }

    /// The saved split layout, when it still fits the hosts: one pane for each, every position used once.
    public var layout: SavedPaneLayout? {
        get {
            guard let layoutData, let layout = try? JSONDecoder().decode(SavedPaneLayout.self, from: layoutData),
                  layout.fits(paneCount: hostIDs.count) else { return nil }
            return layout
        }
        set { layoutData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    /// What to type in each host's pane once connected, one for each host in order (nil: nothing). Always as long as
    /// ``hostIDs``: missing entries read as nil, and extra ones are dropped.
    public var startups: [PaneStartup?] {
        get {
            let stored = startupData.flatMap { try? JSONDecoder().decode([PaneStartup?].self, from: $0) } ?? []
            return hostIDs.indices.map { stored.indices.contains($0) ? stored[$0] : nil }
        }
        set {
            let fitted = hostIDs.indices.map { newValue.indices.contains($0) ? newValue[$0] : nil }
            startupData = fitted.allSatisfy { $0 == nil } ? nil : try? JSONEncoder().encode(fitted)
        }
    }

    /// Sets the hosts and what each types once connected, which go together by position. A change to the list drops
    /// the saved layout, whose panes were the old list's positions, so the panes are then split evenly.
    public func setHosts(_ ids: [UUID], startups: [PaneStartup?] = []) {
        if ids != hostIDs {
            hostIDs = ids
            layoutData = nil
        }
        self.startups = startups
    }

    /// Each host in order, or nil where the host has since been deleted.
    public func resolveHosts(_ hostsByID: [UUID: SSHHost]) -> [SSHHost?] {
        hostIDs.map { hostsByID[$0] }
    }
}

// MARK: - WorkspaceOpening

/// The ways a workspace opens: its hosts as a tab each or as panes of one tab, in the current window or a new one.
public enum WorkspaceOpening: String, CaseIterable, Sendable, Codable {
    case currentWindowTabs
    case currentWindowPanes
    case newWindowTabs
    case newWindowPanes

    public init(newWindow: Bool, panes: Bool) {
        switch (newWindow, panes) {
        case (false, false): self = .currentWindowTabs
        case (false, true): self = .currentWindowPanes
        case (true, false): self = .newWindowTabs
        case (true, true): self = .newWindowPanes
        }
    }

    public var opensNewWindow: Bool { self == .newWindowTabs || self == .newWindowPanes }
    public var opensAsPanes: Bool { self == .currentWindowPanes || self == .newWindowPanes }
}

// MARK: - SavedPaneLayout

/// A tab's split layout as a workspace keeps it: the shape of a ``PaneLayout``, with each pane a position in the
/// workspace's host list rather than a session. Positions, not host ids, so one host can have two panes.
public indirect enum SavedPaneLayout: Codable, Equatable, Sendable {
    public enum Axis: String, Codable, Sendable {
        case horizontal, vertical

        init(_ axis: PaneLayout.Axis) { self = axis == .horizontal ? .horizontal : .vertical }
        var paneAxis: PaneLayout.Axis { self == .horizontal ? .horizontal : .vertical }
    }

    case pane(Int)
    case split(axis: Axis, ratio: Double, first: SavedPaneLayout, second: SavedPaneLayout)

    /// The layout of a tab, its panes numbered in pane order (``PaneLayout/leaves``): pane `n` is the host at
    /// position `n` of the list made from the same tab.
    public init(_ layout: PaneLayout) {
        let positions = Dictionary(uniqueKeysWithValues: layout.leaves.enumerated().map { ($1, $0) })
        func convert(_ node: PaneLayout.Node) -> SavedPaneLayout {
            switch node {
            case .leaf(let id): .pane(positions[id] ?? 0)
            case .split(_, let axis, let ratio, let first, let second):
                .split(axis: Axis(axis), ratio: ratio, first: convert(first), second: convert(second))
            }
        }
        self = convert(layout.root)
    }

    /// The positions of the panes, in pane order.
    public var panes: [Int] {
        switch self {
        case .pane(let position): [position]
        case .split(_, _, let first, let second): first.panes + second.panes
        }
    }

    /// Whether this is a layout for `paneCount` hosts: each of the positions 0..<paneCount used exactly once.
    public func fits(paneCount: Int) -> Bool {
        panes.sorted() == Array(0..<paneCount)
    }

    /// The layout with real sessions: `sessions[n]` takes the place of pane `n`, and a nil there (a host that was
    /// skipped) removes that pane, its space going to its neighbour. Nil when no pane is left, or the layout does not
    /// fit `sessions`.
    public func paneLayout(sessions: [UUID?]) -> PaneLayout? {
        guard fits(paneCount: sessions.count) else { return nil }
        func build(_ node: SavedPaneLayout) -> PaneLayout.Node? {
            switch node {
            case .pane(let position):
                return sessions[position].map { .leaf($0) }
            case .split(let axis, let ratio, let first, let second):
                let a = build(first), b = build(second)
                guard let a else { return b }
                guard let b else { return a }
                let clamped = min(max(ratio, PaneLayout.minimumRatio), PaneLayout.maximumRatio)
                return .split(id: UUID(), axis: axis.paneAxis, ratio: clamped, first: a, second: b)
            }
        }
        return build(self).map(PaneLayout.init(root:))
    }

    /// An even layout for `count` panes, for a workspace with no saved layout: the panes halved again and again,
    /// side by side first and then stacked, so each gets about the same room. Nil for no panes.
    public static func even(count: Int) -> SavedPaneLayout? {
        guard count > 0 else { return nil }
        func build(_ positions: ArraySlice<Int>, axis: Axis) -> SavedPaneLayout {
            guard positions.count > 1 else { return .pane(positions.first!) }
            let half = positions.count / 2
            let next: Axis = axis == .horizontal ? .vertical : .horizontal
            return .split(
                axis: axis, ratio: Double(half) / Double(positions.count),
                first: build(positions.prefix(half), axis: next), second: build(positions.dropFirst(half), axis: next)
            )
        }
        return build(Array(0..<count)[...], axis: .horizontal)
    }
}

// MARK: - PaneStartup

/// What a workspace types into a host's pane once it has connected: a command, or a saved snippet (by id, so editing
/// the snippet changes what is sent).
public enum PaneStartup: Codable, Equatable, Sendable {
    case command(String)
    case snippet(UUID)

    /// The bytes to send, as the snippet palette would send them with every blank left at its default. A command
    /// ends with Return. Nil for an empty command or a snippet that has been deleted.
    public func bytes(snippets: [UUID: Snippet]) -> [UInt8]? {
        switch self {
        case .command(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return SnippetTemplate(trimmed).bytes(values: [:], sendNewline: true)
        case .snippet(let id):
            guard let snippet = snippets[id], !snippet.body.isEmpty else { return nil }
            return SnippetTemplate(snippet.body).bytes(values: [:], sendNewline: snippet.sendNewline)
        }
    }
}
