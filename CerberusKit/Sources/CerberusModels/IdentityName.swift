import Foundation

/// Identity names are how people tell identities apart, so they must be unique.
/// "Prod" and "prod " are the same name; case, accents and surrounding spaces do not
/// make two names different.
public enum IdentityName {
    public enum Problem: Equatable, Sendable {
        case empty
        /// Another identity already has this name (its name as stored).
        case taken(by: String)
    }

    public static func trimmed(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The form two names are compared in.
    public static func key(_ name: String) -> String {
        trimmed(name).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Why `name` can't be used, or `nil` when it can. `excluding` is the identity being
    /// edited, which may keep its own name.
    public static func problem(
        with name: String, among others: [(id: UUID, name: String)], excluding: UUID? = nil
    ) -> Problem? {
        let wanted = key(name)
        if wanted.isEmpty { return .empty }
        if let clash = others.first(where: { $0.id != excluding && key($0.name) == wanted }) {
            return .taken(by: clash.name)
        }
        return nil
    }

    /// `base`, or `base 2`, `base 3`… when that is taken.
    public static func unique(_ base: String, among names: [String]) -> String {
        let root = trimmed(base).isEmpty ? "Identity" : trimmed(base)
        let taken = Set(names.map(key))
        if !taken.contains(key(root)) { return root }
        var number = 2
        while taken.contains(key("\(root) \(number)")) { number += 1 }
        return "\(root) \(number)"
    }

    /// New names for identities that share a name or have none, for data made before
    /// names had to be unique. The first of each name (in the order given) keeps it.
    public static func repairs(for identities: [(id: UUID, name: String)]) -> [UUID: String] {
        var used = Set<String>()
        var pending: [UUID] = []
        for identity in identities {
            let k = key(identity.name)
            if k.isEmpty || used.contains(k) { pending.append(identity.id) } else { used.insert(k) }
        }
        var renames: [UUID: String] = [:]
        var names = identities.map(\.name)
        for id in pending {
            guard let index = identities.firstIndex(where: { $0.id == id }) else { continue }
            let fresh = unique(identities[index].name, among: names.filter { !key($0).isEmpty })
            names[index] = fresh
            renames[id] = fresh
        }
        return renames
    }
}
