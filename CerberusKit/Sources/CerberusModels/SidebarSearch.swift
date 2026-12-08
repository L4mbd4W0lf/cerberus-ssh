import Foundation

/// The sidebar's search box. Words narrow by name, address, user, folder, tags and notes; a word
/// that starts with `#` is a tag (`#prod #eu db`), matched from the start so the list
/// narrows as the tag is typed. Every word must match.
public enum SidebarSearch {
    public struct Query: Equatable, Sendable {
        public var terms: [String]
        public var tags: [String]
        public var isEmpty: Bool { terms.isEmpty && tags.isEmpty }
    }

    /// The parts of a host that can be searched.
    public struct Fields: Sendable {
        public var name: String
        public var hostname: String
        public var username: String
        public var folderPath: [String]
        public var tags: [String]
        public var notes: String

        public init(name: String, hostname: String, username: String = "", folderPath: [String] = [], tags: [String] = [], notes: String = "") {
            self.name = name; self.hostname = hostname; self.username = username
            self.folderPath = folderPath; self.tags = tags; self.notes = notes
        }
    }

    public static func parse(_ text: String) -> Query {
        var terms: [String] = [], tags: [String] = []
        for word in text.split(whereSeparator: \.isWhitespace) {
            if word.hasPrefix("#") {
                let tag = fold(String(word.dropFirst()))
                if !tag.isEmpty { tags.append(tag) }   // a lone "#" is just the start of one
            } else {
                terms.append(fold(String(word)))
            }
        }
        return Query(terms: terms, tags: tags)
    }

    public static func matches(_ query: Query, _ fields: Fields) -> Bool {
        if query.isEmpty { return true }
        let hostTags = fields.tags.map(fold)
        for tag in query.tags where !hostTags.contains(where: { $0.hasPrefix(tag) }) { return false }

        if !query.terms.isEmpty {
            let haystack = ([fields.name, fields.hostname, fields.username] + fields.folderPath + fields.tags + [fields.notes])
                .map(fold).joined(separator: "\n")
            for term in query.terms where !haystack.contains(term) { return false }
        }
        return true
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
