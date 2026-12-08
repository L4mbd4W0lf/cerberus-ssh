import Foundation

/// Fuzzy host search for the ⌘K palette.
///
/// Pure value types, so ranking is testable without SwiftData. Matches host name,
/// hostname, tags, username and folder path. Better matches rank first; among equal
/// matches, recent and frequent hosts win.
public enum QuickConnectSearch {
    public struct Candidate: Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var hostname: String
        public var username: String
        public var tags: [String]
        public var folderPath: [String]
        public var connectionCount: Int
        public var lastConnectedAt: Date?

        public init(
            id: UUID = UUID(), name: String, hostname: String, username: String = "",
            tags: [String] = [], folderPath: [String] = [],
            connectionCount: Int = 0, lastConnectedAt: Date? = nil
        ) {
            self.id = id
            self.name = name
            self.hostname = hostname
            self.username = username
            self.tags = tags
            self.folderPath = folderPath
            self.connectionCount = connectionCount
            self.lastConnectedAt = lastConnectedAt
        }
    }

    /// Candidates matching `query`, best first. An empty query lists every candidate,
    /// ordered by how recently and how often it was used.
    public static func rank(_ query: String, in candidates: [Candidate], now: Date = Date()) -> [Candidate] {
        let tokens = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)

        let scored: [(Candidate, Double)] = candidates.compactMap { candidate in
            guard let match = matchScore(tokens, candidate) else { return nil }
            return (candidate, match * 1000 + usageScore(candidate, now: now))
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.name.localizedCaseInsensitiveCompare(rhs.0.name) == .orderedAscending
            }
            .map(\.0)
    }

    // MARK: Matching

    /// Every token must match some field; the score is the sum of each token's best.
    static func matchScore(_ tokens: [String], _ candidate: Candidate) -> Double? {
        guard !tokens.isEmpty else { return 0 }
        let fields: [(String, Double)] = [
            (candidate.name, 1.0),
            (candidate.hostname, 0.9),
            (candidate.username, 0.5),
            (candidate.folderPath.joined(separator: "/"), 0.6),
        ] + candidate.tags.map { ($0, 0.7) }

        var total = 0.0
        for token in tokens {
            var best: Double?
            for (field, weight) in fields {
                if let score = fieldScore(token, in: field.lowercased()) {
                    best = max(best ?? 0, score * weight)
                }
            }
            guard let best else { return nil }
            total += best
        }
        return total
    }

    /// 1.0 exact, then prefix, word prefix, substring, and finally an in-order
    /// subsequence ("pdb" finds "prod-db"). Nil when it doesn't match at all.
    static func fieldScore(_ token: String, in field: String) -> Double? {
        guard !token.isEmpty, !field.isEmpty else { return nil }
        if field == token { return 1.0 }
        if field.hasPrefix(token) { return 0.9 }
        let separators = CharacterSet(charactersIn: "-_./: ")
        let words = field.components(separatedBy: separators)
        if words.contains(where: { $0.hasPrefix(token) }) { return 0.8 }
        if field.contains(token) { return 0.6 }
        return subsequenceScore(token, in: field)
    }

    private static func subsequenceScore(_ token: String, in field: String) -> Double? {
        var fieldIndex = field.startIndex
        var run = 0
        var longestRun = 0
        for character in token {
            guard let found = field[fieldIndex...].firstIndex(of: character) else { return nil }
            run = (found == fieldIndex) ? run + 1 : 1
            longestRun = max(longestRun, run)
            fieldIndex = field.index(after: found)
        }
        // Tighter, longer runs score higher, but always below a real substring.
        return 0.2 + 0.3 * Double(longestRun) / Double(token.count)
    }

    /// Frequent and recent hosts rank first among equal matches. Always < 1 so it
    /// can reorder ties but never outrank a better text match.
    static func usageScore(_ candidate: Candidate, now: Date) -> Double {
        let frequency = min(1.0, Double(candidate.connectionCount) / 50.0)
        var recency = 0.0
        if let last = candidate.lastConnectedAt {
            let days = max(0, now.timeIntervalSince(last) / 86_400)
            recency = 1.0 / (1.0 + days / 7.0)
        }
        return (frequency * 0.4 + recency * 0.6) * 0.99
    }
}
