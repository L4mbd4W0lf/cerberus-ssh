import Foundation

/// The colours a tree node can be given, to tell folders (and so hosts) apart at a glance: production red,
/// staging amber, and so on. Stored as the name in `TreeNode.colorTag`; the app turns it into a colour.
public enum NodeColor: String, CaseIterable, Sendable, Codable {
    case red, orange, yellow, green, teal, blue, purple, pink, graphite

    public var displayName: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .teal: "Teal"
        case .blue: "Blue"
        case .purple: "Purple"
        case .pink: "Pink"
        case .graphite: "Graphite"
        }
    }

    /// The colour a tag names; nil for no tag or one this version does not know (a backup from a later version).
    public init?(tag: String?) {
        guard let tag, let found = NodeColor(rawValue: tag) else { return nil }
        self = found
    }
}

extension TreeNode {
    /// This node's own colour.
    public var ownColor: NodeColor? { NodeColor(tag: colorTag) }

    /// The colour shown for this node: its own, else the nearest one set on a folder above it, so colouring
    /// "Production" colours everything inside it unless a subfolder says otherwise.
    public var effectiveColor: NodeColor? {
        var node: TreeNode? = self
        var steps = 0
        while let current = node, steps < 64 {
            if let own = current.ownColor { return own }
            node = current.parent
            steps += 1
        }
        return nil
    }
}

extension SSHHost {
    /// The colour of the host's node (see ``TreeNode/effectiveColor``); nil for a host with no coloured folder above it.
    public var effectiveColor: NodeColor? { node?.effectiveColor }
}
