import Foundation

/// Where a dragged row lands relative to the row it is dropped on.
public enum DropPosition: Equatable, Sendable {
    /// Just above the row, as its sibling.
    case above
    /// In the folder, at its end.
    case inside
    /// Just below the row, as its sibling.
    case below

    /// A folder's row keeps a quarter at each edge for placing beside it and files what is dropped on its middle
    /// inside; a host's row is split in half. `y` is the pointer's distance from the top of a row `height` tall.
    public init(y: Double, height: Double, isFolder: Bool) {
        let fraction = height > 0 ? y / height : 0.5
        if isFolder {
            self = fraction < 0.25 ? .above : fraction > 0.75 ? .below : .inside
        } else {
            self = fraction < 0.5 ? .above : .below
        }
    }
}

/// Rearranging the tree by drag and drop in Custom Order: moving a node beside or into another, and keeping
/// ``TreeNode/sortOrder`` numbered 0, 1, 2… among the siblings it leaves and the ones it joins.
public enum NodeReordering {
    /// The nodes directly under `parent` (nil: the top level), in Custom Order.
    public static func siblings(under parent: TreeNode?, in nodes: [TreeNode]) -> [TreeNode] {
        let level = parent.map { $0.children ?? [] } ?? nodes.filter { $0.parent == nil }
        return level.sorted(by: NodeTree.customPrecedes)
    }

    /// Whether `dragged` can be dropped on `target` at `position`: not onto itself, not inside a host, and not
    /// into its own subtree.
    public static func canMove(_ dragged: TreeNode, to target: TreeNode, position: DropPosition) -> Bool {
        guard dragged.id != target.id else { return false }
        if position == .inside {
            return target.isFolder && dragged.canMove(under: target)
        }
        return dragged.canMove(under: target.parent)
    }

    /// Moves `dragged` above, below or inside `target`. Returns whether anything changed.
    ///
    /// - Parameter targetIsOpen: the target is a folder shown open with rows in it. Just below its row is then
    ///   just above its first row, so that is where a drop below it goes: first in the folder.
    @discardableResult
    public static func move(
        _ dragged: TreeNode, to target: TreeNode, position: DropPosition, targetIsOpen: Bool = false,
        in nodes: [TreeNode]
    ) -> Bool {
        move([dragged], to: target, position: position, targetIsOpen: targetIsOpen, in: nodes)
    }

    /// Moves several nodes together, keeping the order `dragged` lists them in. A node that can't go there is
    /// left out (the target itself, or a folder that would go into its own subtree), and so is one inside
    /// another folder that is moving, since it travels with it. Returns whether anything changed.
    @discardableResult
    public static func move(
        _ dragged: [TreeNode], to target: TreeNode, position: DropPosition, targetIsOpen: Bool = false,
        in nodes: [TreeNode]
    ) -> Bool {
        let opensBelow = position == .below && targetIsOpen && target.isFolder && !(target.children ?? []).isEmpty
        let position = opensBelow ? DropPosition.inside : position
        let moving = movable(dragged) { canMove($0, to: target, position: position) }
        guard !moving.isEmpty else { return false }
        let movingIDs = Set(moving.map(\.id))
        let newParent = position == .inside ? target : target.parent
        var landing = siblings(under: newParent, in: nodes).filter { !movingIDs.contains($0.id) }
        switch position {
        case .inside:
            landing.insert(contentsOf: moving, at: opensBelow ? 0 : landing.count)
        case .above, .below:
            guard let index = landing.firstIndex(where: { $0.id == target.id }) else { return false }
            landing.insert(contentsOf: moving, at: position == .above ? index : index + 1)
        }
        return place(moving, under: newParent, among: landing, in: nodes)
    }

    /// Moves `dragged` to the end of the top level. Returns whether anything changed.
    @discardableResult
    public static func moveToTopLevel(_ dragged: TreeNode, in nodes: [TreeNode]) -> Bool {
        moveToTopLevel([dragged], in: nodes)
    }

    /// Moves several nodes to the end of the top level, in the order given. Returns whether anything changed.
    @discardableResult
    public static func moveToTopLevel(_ dragged: [TreeNode], in nodes: [TreeNode]) -> Bool {
        let moving = movable(dragged) { _ in true }
        guard !moving.isEmpty else { return false }
        let movingIDs = Set(moving.map(\.id))
        let landing = siblings(under: nil, in: nodes).filter { !movingIDs.contains($0.id) } + moving
        return place(moving, under: nil, among: landing, in: nodes)
    }

    /// `dragged` without repeats, without nodes `allowed` turns down, and without nodes inside another one of them.
    private static func movable(_ dragged: [TreeNode], allowed: (TreeNode) -> Bool) -> [TreeNode] {
        var seen = Set<UUID>()
        let unique = dragged.filter { seen.insert($0.id).inserted && allowed($0) }
        return unique.filter { node in
            !unique.contains { $0.id != node.id && node.isInside($0) }
        }
    }

    /// Puts `moving` under `newParent` and numbers `landing`, which holds them, in order; the folders they left are
    /// numbered too. Nothing is touched, and false returned, when that would change nothing.
    private static func place(
        _ moving: [TreeNode], under newParent: TreeNode?, among landing: [TreeNode], in nodes: [TreeNode]
    ) -> Bool {
        let movingIDs = Set(moving.map(\.id))
        // What each folder they come from holds, read before anything moves.
        var departures: [(parent: TreeNode?, remaining: [TreeNode])] = []
        for parent in moving.map(\.parent) where parent?.id != newParent?.id {
            if !departures.contains(where: { $0.parent?.id == parent?.id }) {
                departures.append((parent, siblings(under: parent, in: nodes).filter { !movingIDs.contains($0.id) }))
            }
        }
        if departures.isEmpty {
            let before = siblings(under: newParent, in: nodes)
            if before.map(\.id) == landing.map(\.id), before.enumerated().allSatisfy({ $0.element.sortOrder == $0.offset }) {
                return false
            }
        }
        for node in moving where node.parent?.id != newParent?.id { node.parent = newParent }
        for (index, node) in landing.enumerated() where node.sortOrder != index { node.sortOrder = index }
        for departure in departures {
            for (index, node) in departure.remaining.enumerated() where node.sortOrder != index { node.sortOrder = index }
        }
        return true
    }
}
