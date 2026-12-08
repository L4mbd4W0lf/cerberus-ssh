import Foundation
import CoreGraphics

/// Where, within a pane, a dragged tab is dropped, and so which side of that pane it joins:
/// to the right or left of the pane's middle, or below or above it.
public enum PaneDropZone: Equatable, Sendable {
    case left, right, top, bottom

    /// The side nearest the pointer, judged from the centre of `frame`: whichever of the
    /// horizontal and vertical offsets is larger (as a share of the width or height) wins,
    /// so the four zones meet along the diagonals. `nil` for an empty area.
    public static func zone(at point: CGPoint, in frame: CGRect) -> PaneDropZone? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        let dx = (point.x - frame.midX) / frame.width
        let dy = (point.y - frame.midY) / frame.height
        if abs(dx) >= abs(dy) { return dx >= 0 ? .right : .left }
        return dy >= 0 ? .bottom : .top
    }

    public var axis: PaneLayout.Axis {
        switch self {
        case .left, .right: .horizontal
        case .top, .bottom: .vertical
        }
    }

    /// Whether the dropped tab goes first (left or top).
    public var isBefore: Bool { self == .left || self == .top }

    /// The half of `frame` the tab would occupy, for showing where it will go.
    public func highlight(in frame: CGRect) -> CGRect {
        switch self {
        case .left: CGRect(x: frame.minX, y: frame.minY, width: frame.width / 2, height: frame.height)
        case .right: CGRect(x: frame.midX, y: frame.minY, width: frame.width / 2, height: frame.height)
        case .top: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height / 2)
        case .bottom: CGRect(x: frame.minX, y: frame.midY, width: frame.width, height: frame.height / 2)
        }
    }

    public var title: String {
        switch self {
        case .left: "Split left"
        case .right: "Split right"
        case .top: "Split above"
        case .bottom: "Split below"
        }
    }
}

/// The pane a dragged tab is over, and the side of it the tab would join.
public struct PaneDropTarget: Equatable, Sendable {
    public var pane: UUID
    public var zone: PaneDropZone
    /// Where the pane is drawn.
    public var frame: CGRect

    /// The half of the pane the dropped tab would take.
    public var highlight: CGRect { zone.highlight(in: frame) }

    /// The pane under `point`, from a layout's pane frames, and the side of it nearest the point. On a divider, the
    /// nearest pane, so the highlight does not flicker off while crossing one. `excluding` is a pane that cannot be a
    /// target (the pane being dragged): over it there is no target. `nil` when there are no panes.
    public static func find(at point: CGPoint, in panes: [UUID: CGRect], excluding: UUID? = nil) -> PaneDropTarget? {
        func distance(_ frame: CGRect) -> CGFloat {
            let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
            return dx * dx + dy * dy
        }
        // Sorted, so two panes the same distance away (on a divider's exact centre) always give the same answer.
        guard let (id, frame) = panes.sorted(by: { ($0.value.minX, $0.value.minY) < ($1.value.minX, $1.value.minY) })
            .min(by: { distance($0.value) < distance($1.value) }),
              id != excluding,
              let zone = PaneDropZone.zone(at: point, in: frame) else { return nil }
        return PaneDropTarget(pane: id, zone: zone, frame: frame)
    }
}
