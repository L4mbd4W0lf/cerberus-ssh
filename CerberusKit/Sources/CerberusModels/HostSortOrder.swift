import Foundation

/// How the Hosts sidebar orders what is in each folder (Settings ▸ Behaviour ▸ Sidebar, Host ▸ Sort Hosts By).
/// The choice is kept in this Mac's user defaults.
public enum HostSortOrder: String, CaseIterable, Identifiable, Sendable {
    case nameAscending = "name"
    case nameDescending = "nameDescending"
    case recentlyConnected = "recent"
    case mostConnected = "frequent"
    case address = "address"
    case custom = "custom"

    public static let `default` = HostSortOrder.nameAscending

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .nameAscending: "Name (A–Z)"
        case .nameDescending: "Name (Z–A)"
        case .recentlyConnected: "Recently Connected"
        case .mostConnected: "Most Connected"
        case .address: "Address"
        case .custom: "Custom Order"
        }
    }

    /// Whether rows can be dragged to rearrange them: only in Custom Order.
    public var allowsReordering: Bool { self == .custom }

    public var explanation: String {
        switch self {
        case .nameAscending: "Folders first, then hosts, each by name."
        case .nameDescending: "Folders first, then hosts, each by name from Z to A."
        case .recentlyConnected: "Folders first by name, then hosts with the most recently used first. Hosts never connected to come last, by name."
        case .mostConnected: "Folders first by name, then hosts with the most connections first."
        case .address: "Folders first by name, then hosts by their address and port."
        case .custom: "Folders and hosts in the order you drag them into, mixed in one list. Drag a row to move it."
        }
    }
}
