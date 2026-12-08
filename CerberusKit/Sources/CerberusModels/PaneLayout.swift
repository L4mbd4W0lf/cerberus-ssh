import Foundation
import CoreGraphics

/// The arrangement of terminal panes inside one tab: a binary tree of
/// splits whose leaves are session ids.
///
/// Pure value type. The UI asks for *frames* and places each pane by identity rather
/// than nesting views in the tree's shape, so splitting or closing a pane never
/// rebuilds the other terminals and their scrollback.
public struct PaneLayout: Equatable, Sendable {
    public enum Axis: Sendable, Equatable {
        /// Panes side by side (a vertical divider): "split right", ⌘D.
        case horizontal
        /// Panes stacked (a horizontal divider): "split down", ⇧⌘D.
        case vertical
    }

    public indirect enum Node: Equatable, Sendable {
        case leaf(UUID)
        case split(id: UUID, axis: Axis, ratio: Double, first: Node, second: Node)
    }

    public struct Divider: Equatable, Sendable {
        public var splitID: UUID
        public var axis: Axis
        public var frame: CGRect
        /// The region the divider moves within, for converting a drag into a ratio.
        public var container: CGRect
    }

    public var root: Node

    public init(leaf: UUID) { root = .leaf(leaf) }
    public init(root: Node) { self.root = root }

    public static let minimumRatio = 0.15
    public static let maximumRatio = 0.85

    // MARK: Queries

    /// Session ids, left-to-right / top-to-bottom.
    public var leaves: [UUID] {
        func walk(_ node: Node) -> [UUID] {
            switch node {
            case .leaf(let id): [id]
            case .split(_, _, _, let first, let second): walk(first) + walk(second)
            }
        }
        return walk(root)
    }

    public var count: Int { leaves.count }
    public func contains(_ id: UUID) -> Bool { leaves.contains(id) }

    /// The pane after (or before, with a negative `offset`) `leaf`, wrapping around.
    public func neighbor(of leaf: UUID, offset: Int) -> UUID? {
        let all = leaves
        guard let index = all.firstIndex(of: leaf), !all.isEmpty else { return nil }
        let target = ((index + offset) % all.count + all.count) % all.count
        return all[target]
    }

    public enum Direction: Sendable, CaseIterable { case left, right, up, down }

    /// The pane that lies in `direction` from `leaf`, judged by where the panes are drawn: of those wholly on
    /// that side that share some of its edge, the nearest, and among equals the one sharing the most. `nil`
    /// when nothing is that way (it does not wrap).
    public func neighbor(of leaf: UUID, toward direction: Direction) -> UUID? {
        let frames = geometry(in: CGRect(x: 0, y: 0, width: 1000, height: 1000), dividerThickness: 0).panes
        guard let here = frames[leaf] else { return nil }
        let slack: CGFloat = 0.5
        var best: (id: UUID, gap: CGFloat, shared: CGFloat)?
        // In pane order, so a tie goes to the first (the top or the left one) every time.
        for id in leaves where id != leaf {
            guard let frame = frames[id] else { continue }
            let gap: CGFloat, shared: CGFloat
            switch direction {
            case .right: gap = frame.minX - here.maxX; shared = min(here.maxY, frame.maxY) - max(here.minY, frame.minY)
            case .left: gap = here.minX - frame.maxX; shared = min(here.maxY, frame.maxY) - max(here.minY, frame.minY)
            case .down: gap = frame.minY - here.maxY; shared = min(here.maxX, frame.maxX) - max(here.minX, frame.minX)
            case .up: gap = here.minY - frame.maxY; shared = min(here.maxX, frame.maxX) - max(here.minX, frame.minX)
            }
            guard gap >= -slack, shared > slack else { continue }
            if best == nil || gap < best!.gap - slack || (abs(gap - best!.gap) <= slack && shared > best!.shared) {
                best = (id, gap, shared)
            }
        }
        return best?.id
    }

    // MARK: Edits (each returns a new layout)

    /// Splits `leaf`, placing `newLeaf` after it (to the right, or below), or before it
    /// (to the left, or above) with `before`. Unknown ids leave the layout as is.
    public func splitting(_ leaf: UUID, axis: Axis, with newLeaf: UUID, before: Bool = false) -> PaneLayout {
        inserting(PaneLayout(leaf: newLeaf), beside: leaf, axis: axis, before: before)
    }

    /// Splits `leaf` and puts every pane of `other` in the new half: after it (to the right, or below), or before it
    /// (to the left, or above) with `before`. `other`'s own arrangement is kept as one part of the split, and the
    /// rest of this layout is left alone. Unknown ids leave the layout as is.
    public func inserting(_ other: PaneLayout, beside leaf: UUID, axis: Axis, before: Bool = false) -> PaneLayout {
        func rewrite(_ node: Node) -> Node {
            switch node {
            case .leaf(let id) where id == leaf:
                .split(
                    id: UUID(), axis: axis, ratio: 0.5,
                    first: before ? other.root : node, second: before ? node : other.root
                )
            case .leaf:
                node
            case .split(let id, let axis, let ratio, let first, let second):
                .split(id: id, axis: axis, ratio: ratio, first: rewrite(first), second: rewrite(second))
            }
        }
        return PaneLayout(root: rewrite(root))
    }

    /// Removes `leaf`, giving its space to its sibling. `nil` when it was the last pane.
    public func removing(_ leaf: UUID) -> PaneLayout? {
        func prune(_ node: Node) -> Node? {
            switch node {
            case .leaf(let id):
                return id == leaf ? nil : node
            case .split(let id, let axis, let ratio, let first, let second):
                switch (prune(first), prune(second)) {
                case (nil, nil): return nil
                case (let only?, nil), (nil, let only?): return only
                case (let a?, let b?): return .split(id: id, axis: axis, ratio: ratio, first: a, second: b)
                }
            }
        }
        return prune(root).map(PaneLayout.init(root:))
    }

    /// Moves a divider, clamped so no pane collapses to nothing.
    public func settingRatio(_ ratio: Double, forSplit splitID: UUID) -> PaneLayout {
        let clamped = min(Self.maximumRatio, max(Self.minimumRatio, ratio))
        func rewrite(_ node: Node) -> Node {
            guard case .split(let id, let axis, let current, let first, let second) = node else { return node }
            return .split(
                id: id, axis: axis, ratio: id == splitID ? clamped : current,
                first: rewrite(first), second: rewrite(second)
            )
        }
        return PaneLayout(root: rewrite(root))
    }

    // MARK: Geometry

    public struct Geometry: Equatable, Sendable {
        public var panes: [UUID: CGRect]
        public var dividers: [Divider]
    }

    /// Frames for every pane and divider inside `bounds`, leaving `dividerThickness`
    /// between neighbours.
    public func geometry(in bounds: CGRect, dividerThickness: CGFloat = 6) -> Geometry {
        var panes: [UUID: CGRect] = [:]
        var dividers: [Divider] = []

        func layout(_ node: Node, in rect: CGRect) {
            switch node {
            case .leaf(let id):
                panes[id] = rect

            case .split(let id, let axis, let ratio, let first, let second):
                switch axis {
                case .horizontal:
                    let usable = max(0, rect.width - dividerThickness)
                    let firstWidth = (usable * ratio).rounded()
                    let firstRect = CGRect(x: rect.minX, y: rect.minY, width: firstWidth, height: rect.height)
                    let bar = CGRect(x: rect.minX + firstWidth, y: rect.minY, width: dividerThickness, height: rect.height)
                    let secondRect = CGRect(x: bar.maxX, y: rect.minY, width: max(0, usable - firstWidth), height: rect.height)
                    dividers.append(Divider(splitID: id, axis: axis, frame: bar, container: rect))
                    layout(first, in: firstRect)
                    layout(second, in: secondRect)

                case .vertical:
                    let usable = max(0, rect.height - dividerThickness)
                    let firstHeight = (usable * ratio).rounded()
                    let firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstHeight)
                    let bar = CGRect(x: rect.minX, y: rect.minY + firstHeight, width: rect.width, height: dividerThickness)
                    let secondRect = CGRect(x: rect.minX, y: bar.maxY, width: rect.width, height: max(0, usable - firstHeight))
                    dividers.append(Divider(splitID: id, axis: axis, frame: bar, container: rect))
                    layout(first, in: firstRect)
                    layout(second, in: secondRect)
                }
            }
        }
        layout(root, in: bounds)
        return Geometry(panes: panes, dividers: dividers)
    }

    /// The ratio that puts a divider's centre at `point`, given its container.
    public static func ratio(forDragTo point: CGPoint, divider: Divider, thickness: CGFloat = 6) -> Double {
        switch divider.axis {
        case .horizontal:
            let usable = max(1, divider.container.width - thickness)
            return Double((point.x - divider.container.minX - thickness / 2) / usable)
        case .vertical:
            let usable = max(1, divider.container.height - thickness)
            return Double((point.y - divider.container.minY - thickness / 2) / usable)
        }
    }
}
