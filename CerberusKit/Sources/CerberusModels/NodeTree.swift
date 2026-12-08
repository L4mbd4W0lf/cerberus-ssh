import Foundation

/// The sidebar's tree: the ``TreeNode``s arranged for display, which is the ordering
/// and the filtering. Pure functions over the nodes, so the rules are testable.
public enum NodeTree {
    /// A node as the sidebar shows it: the node and the rows beneath it that survived the filter, in order.
    public struct Row: Identifiable {
        public let node: TreeNode
        public let children: [Row]

        /// The node's ``TreeNode/rowID``, so a row's id is what the sidebar selects.
        public var id: UUID { node.rowID }

        /// The ids of every folder below this row, at any depth (not this row itself).
        public var descendantFolderIDs: [UUID] {
            children.flatMap { child -> [UUID] in
                child.node.isFolder ? [child.node.id] + child.descendantFolderIDs : []
            }
        }
    }

    /// The top-level rows. Each level lists its folders first, then its hosts, ordered by `order`.
    ///
    /// - Parameter nodes: every node in the store; those with no parent are the top level.
    /// - Parameter showsHost: hosts it turns down are left out, and so are folders left with nothing in them.
    /// - Parameter hidesEmptyFolders: also hide folders with nothing in them, as while searching.
    /// - Parameter order: how each level is sorted.
    public static func build(
        nodes: [TreeNode], showsHost: (SSHHost) -> Bool = { _ in true }, hidesEmptyFolders: Bool = false,
        order: HostSortOrder = .default
    ) -> [Row] {
        let filtersHosts = hidesEmptyFolders

        func rows(of level: [TreeNode], visited: Set<UUID>) -> [Row] {
            let fresh = level.filter { !visited.contains($0.id) }
            return sorted(fresh, by: order).compactMap { node -> Row? in
                if let host = node.host {
                    return showsHost(host) ? Row(node: node, children: []) : nil
                }
                let inner = rows(of: node.children ?? [], visited: visited.union([node.id]))
                if filtersHosts && inner.isEmpty { return nil }
                return Row(node: node, children: inner)
            }
        }
        return rows(of: nodes.filter { $0.parent == nil }, visited: [])
    }

    /// One level, sorted: folders first by name, then hosts. Names sort the way a file browser sorts them:
    /// numbers count by value ("web2" before "web10"), and case and accents are ignored. Ties fall back to
    /// the id, so the order is stable.
    static func sorted(_ level: [TreeNode], by order: HostSortOrder) -> [TreeNode] {
        // Custom Order is one list, folders and hosts mixed, in the order the user dragged them into.
        if order == .custom { return level.sorted(by: customPrecedes) }

        func byName(_ a: TreeNode, _ b: TreeNode, descending: Bool = false) -> Bool {
            let comparison = a.title.localizedStandardCompare(b.title)
            if comparison == .orderedSame { return a.id.uuidString < b.id.uuidString }
            return descending ? comparison == .orderedDescending : comparison == .orderedAscending
        }

        let descending = order == .nameDescending
        let folders = level.filter(\.isFolder).sorted { byName($0, $1, descending: descending) }
        let hosts = level.filter(\.isHost).sorted { a, b in
            guard let x = a.host, let y = b.host else { return byName(a, b) }
            switch order {
            case .recentlyConnected:
                switch (x.lastConnectedAt, y.lastConnectedAt) {
                case let (p?, q?) where p != q: return p > q
                case (.some, nil): return true
                case (nil, .some): return false
                default: return byName(a, b)
                }
            case .mostConnected:
                if x.connectionCount != y.connectionCount { return x.connectionCount > y.connectionCount }
                return byName(a, b)
            case .address:
                let comparison = x.hostname.localizedStandardCompare(y.hostname)
                if comparison != .orderedSame { return comparison == .orderedAscending }
                if x.port != y.port { return x.port < y.port }
                return byName(a, b)
            case .nameAscending, .nameDescending, .custom:
                return byName(a, b, descending: descending)
            }
        }
        return folders + hosts
    }

    /// Custom Order: by ``TreeNode/sortOrder``; nodes that share one (a catalogue from before the order existed has
    /// them all at 0) by name, then id, so the order is stable.
    static func customPrecedes(_ a: TreeNode, _ b: TreeNode) -> Bool {
        if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
        let comparison = a.title.localizedStandardCompare(b.title)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        return a.id.uuidString < b.id.uuidString
    }

    /// Every tag in use, sorted, with how many hosts carry it.
    public static func tagCounts(hosts: [SSHHost]) -> [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for host in hosts { for tag in Set(host.tags) where !tag.isEmpty { counts[tag, default: 0] += 1 } }
        return counts.map { (tag: $0.key, count: $0.value) }
            .sorted { $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending }
    }
}
