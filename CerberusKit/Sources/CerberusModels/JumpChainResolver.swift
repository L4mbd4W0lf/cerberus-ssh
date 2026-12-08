import Foundation

/// Resolves and validates ordered ProxyJump chains.
///
/// Chains are stored as ordered `[UUID]` on ``SSHHost`` rather than as a SwiftData
/// relationship, so validation lives here instead of in the model.
public enum JumpChainResolver {
    /// Chain depth is capped at 8.
    public static let maximumDepth = 8

    public enum ChainError: Error, Equatable, CustomStringConvertible {
        case cycleDetected(at: UUID)
        case tooDeep(depth: Int)
        case unknownHost(UUID)

        public var description: String {
            switch self {
            case .cycleDetected(let id):
                "Jump chain revisits host \(id.uuidString), which would loop forever."
            case .tooDeep(let depth):
                "Jump chain is \(depth) hops deep; the maximum is \(maximumDepth)."
            case .unknownHost(let id):
                "Jump chain references host \(id.uuidString), which no longer exists."
            }
        }
    }

    /// Expands `host`'s chain into the ordered list of hops to dial before it.
    ///
    /// Nested chains are flattened: if A jumps via B, and B jumps via C, reaching A
    /// means dialling C, then B, then A.
    public static func resolve(
        for host: SSHHost,
        lookup: (UUID) -> SSHHost?
    ) throws -> [SSHHost] {
        var visited: Set<UUID> = [host.id]
        var hops: [SSHHost] = []
        try expand(host.jumpHostIDs, lookup: lookup, visited: &visited, hops: &hops)
        guard hops.count <= maximumDepth else {
            throw ChainError.tooDeep(depth: hops.count)
        }
        return hops
    }

    private static func expand(
        _ ids: [UUID],
        lookup: (UUID) -> SSHHost?,
        visited: inout Set<UUID>,
        hops: inout [SSHHost]
    ) throws {
        for id in ids {
            guard let hop = lookup(id) else { throw ChainError.unknownHost(id) }
            guard visited.insert(id).inserted else { throw ChainError.cycleDetected(at: id) }
            guard hops.count < maximumDepth else { throw ChainError.tooDeep(depth: hops.count + 1) }
            try expand(hop.jumpHostIDs, lookup: lookup, visited: &visited, hops: &hops)
            hops.append(hop)
        }
    }

    /// Validates a proposed chain before it is saved.
    public static func validate(
        proposedChain ids: [UUID],
        for host: SSHHost,
        lookup: (UUID) -> SSHHost?
    ) -> ChainError? {
        var visited: Set<UUID> = [host.id]
        var hops: [SSHHost] = []
        do {
            try expand(ids, lookup: lookup, visited: &visited, hops: &hops)
            if hops.count > maximumDepth { return .tooDeep(depth: hops.count) }
            return nil
        } catch let error as ChainError {
            return error
        } catch {
            return nil
        }
    }
}
