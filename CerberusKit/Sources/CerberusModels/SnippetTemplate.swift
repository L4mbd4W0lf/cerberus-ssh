import Foundation

/// A snippet body with `{{placeholders}}`.
///
/// - `{{name}}` asks for a value; `{{name:default}}` pre-fills one.
/// - The same name used twice asks once and fills both.
/// - `\{{` writes a literal `{{`.
///
/// Values come from a person typing into a form and end up as keystrokes on a server, so they
/// are sanitised: control characters and line breaks are stripped, which means a value can never
/// run extra commands or inject escape sequences.
public struct SnippetTemplate: Equatable, Sendable {
    public struct Placeholder: Equatable, Sendable, Identifiable {
        public var name: String
        public var defaultValue: String?
        public var id: String { name }
    }

    enum Segment: Equatable, Sendable {
        case text(String)
        case placeholder(name: String)
    }

    let segments: [Segment]

    /// One entry per distinct name, in order of first appearance. The first default wins.
    public let placeholders: [Placeholder]

    public init(_ body: String) {
        var segments: [Segment] = []
        var found: [Placeholder] = []
        var literal = ""
        var index = body.startIndex

        func flush() {
            if !literal.isEmpty { segments.append(.text(literal)); literal = "" }
        }

        while index < body.endIndex {
            // An escaped opener is written out literally.
            if body[index...].hasPrefix("\\{{") {
                literal += "{{"
                index = body.index(index, offsetBy: 3)
                continue
            }
            if body[index...].hasPrefix("{{"),
               let close = body.range(of: "}}", range: body.index(index, offsetBy: 2)..<body.endIndex) {
                let inner = String(body[body.index(index, offsetBy: 2)..<close.lowerBound])
                if let parsed = Self.parsePlaceholder(inner) {
                    flush()
                    segments.append(.placeholder(name: parsed.name))
                    if !found.contains(where: { $0.name == parsed.name }) { found.append(parsed) }
                    index = close.upperBound
                    continue
                }
            }
            literal.append(body[index])
            index = body.index(after: index)
        }
        flush()
        self.segments = segments
        self.placeholders = found
    }

    /// `name` or `name:default`. Names are short and plain, so stray braces in shell code
    /// (`${{x}}`, awk programs) aren't mistaken for placeholders.
    private static func parsePlaceholder(_ inner: String) -> Placeholder? {
        let parts = inner.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let name = parts[0].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 40,
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == " " }) else { return nil }
        let defaultValue = parts.count > 1 ? String(parts[1]) : nil
        return Placeholder(name: name, defaultValue: defaultValue)
    }

    public var hasPlaceholders: Bool { !placeholders.isEmpty }

    /// The text to type, with each placeholder replaced by its (sanitised) value, the
    /// default when none was given, or nothing.
    public func expand(_ values: [String: String]) -> String {
        var out = ""
        for segment in segments {
            switch segment {
            case .text(let text):
                out += text
            case .placeholder(let name):
                let fallback = placeholders.first { $0.name == name }?.defaultValue ?? ""
                out += Self.sanitise(values[name] ?? fallback)
            }
        }
        return out
    }

    /// Removes anything that is not plain text: control characters (including escape), DEL,
    /// and line breaks, which become a single space.
    public static func sanitise(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D: out += " "
            case 0x09: out += "\t"
            case 0..<0x20, 0x7F: continue
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// The bytes to send: the expanded body with line breaks as Return (CR), plus a final
    /// Return when `sendNewline` is set.
    public func bytes(values: [String: String], sendNewline: Bool) -> [UInt8] {
        var text = expand(values)
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        if sendNewline && !text.hasSuffix("\r") { text += "\r" }
        return Array(text.utf8)
    }
}

/// Finding snippets for the palette (⌘⇧K), and which of them apply to a host.
public enum SnippetSearch {
    public struct Candidate: Sendable, Equatable {
        public var id: UUID
        public var title: String
        public var body: String
        public var tags: [String]
        /// Empty means every host.
        public var scopeHostIDs: [UUID]

        public init(id: UUID = UUID(), title: String, body: String, tags: [String] = [], scopeHostIDs: [UUID] = []) {
            self.id = id; self.title = title; self.body = body; self.tags = tags; self.scopeHostIDs = scopeHostIDs
        }

        func applies(to hostID: UUID?) -> Bool {
            scopeHostIDs.isEmpty || (hostID.map(scopeHostIDs.contains) ?? false)
        }
    }

    /// Snippets that apply to `hostID`, best match first. Title matches outrank tags, which
    /// outrank the body; an empty query lists everything alphabetically.
    public static func rank(_ query: String, in candidates: [Candidate], for hostID: UUID?) -> [Candidate] {
        let applicable = candidates.filter { $0.applies(to: hostID) }
        let tokens = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            return applicable.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }

        let scored: [(Candidate, Double)] = applicable.compactMap { candidate in
            var total = 0.0
            for token in tokens {
                var best: Double?
                let fields: [(String, Double)] = [(candidate.title, 1.0), (candidate.body, 0.35)]
                    + candidate.tags.map { ($0, 0.7) }
                for (field, weight) in fields {
                    if let score = QuickConnectSearch.fieldScore(token, in: field.lowercased()) {
                        best = max(best ?? 0, score * weight)
                    }
                }
                guard let best else { return nil }
                total += best
            }
            return (candidate, total)
        }
        return scored
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.title.localizedCaseInsensitiveCompare($1.0.title) == .orderedAscending }
            .map(\.0)
    }
}

/// Typing once into several panes.
public enum Broadcast {
    /// The panes a keystroke typed in `source` is mirrored to: every other pane in `set` that is
    /// still in the tab, in pane order. Nothing at all unless `source` is itself in the set, so
    /// typing in a pane you left out never reaches the others.
    public static func targets(from source: UUID, set: Set<UUID>, tabPanes: [UUID]) -> [UUID] {
        guard set.contains(source) else { return [] }
        return tabPanes.filter { $0 != source && set.contains($0) }
    }

    /// Every pane that should receive text sent to the group (a snippet, say): the set itself
    /// when `source` is in it, otherwise just `source`.
    public static func recipients(from source: UUID, set: Set<UUID>, tabPanes: [UUID]) -> [UUID] {
        guard set.contains(source) else { return [source] }
        return tabPanes.filter { set.contains($0) }
    }

    public static func toggle(_ pane: UUID, in set: Set<UUID>) -> Set<UUID> {
        var result = set
        if result.contains(pane) { result.remove(pane) } else { result.insert(pane) }
        return result
    }

    /// Drops panes that no longer exist, so a closed pane can't linger in the set.
    public static func pruned(_ set: Set<UUID>, panes: [UUID]) -> Set<UUID> {
        set.intersection(panes)
    }
}
