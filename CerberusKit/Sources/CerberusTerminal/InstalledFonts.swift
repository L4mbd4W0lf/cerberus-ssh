import AppKit

/// Every font installed on this Mac that the terminal can use, one entry per family.
///
/// A terminal draws a grid, so fixed-width fonts are listed first; the rest are still
/// offered, because people have fonts they want (a proportional font simply won't line up).
public struct InstalledFonts: Sendable {
    public struct Entry: Identifiable, Hashable, Sendable {
        /// What to show: the family name.
        public let label: String
        /// What is stored and what ``TerminalAppearance`` looks the font up by.
        public let postScriptName: String
        public let isFixedWidth: Bool
        public var id: String { postScriptName }
    }

    public var monospaced: [Entry]
    public var other: [Entry]

    public var all: [Entry] { monospaced + other }

    public func contains(_ postScriptName: String) -> Bool {
        postScriptName == TerminalAppearance.systemMonospacedName || all.contains { $0.postScriptName == postScriptName }
    }

    /// Reads the font list from the system. Not instant (hundreds of families), so callers
    /// keep the result rather than asking on every redraw.
    public static func load() -> InstalledFonts {
        let manager = NSFontManager.shared
        var fixed: [Entry] = [], rest: [Entry] = []

        for family in manager.availableFontFamilies {
            guard let members = manager.availableMembers(ofFontFamily: family), !members.isEmpty else { continue }
            guard let face = regularFace(of: members), NSFont(name: face, size: 12) != nil,
                  let font = NSFont(name: face, size: 12) else { continue }
            let entry = Entry(label: family, postScriptName: face, isFixedWidth: font.isFixedPitch)
            if font.isFixedPitch { fixed.append(entry) } else { rest.append(entry) }
        }

        let byName: (Entry, Entry) -> Bool = { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        let system = Entry(label: "SF Mono (system)", postScriptName: TerminalAppearance.systemMonospacedName, isFixedWidth: true)
        return InstalledFonts(monospaced: [system] + fixed.sorted(by: byName), other: rest.sorted(by: byName))
    }

    /// The plain upright face of a family: "Regular", "Book", "Roman" or "Medium", else the
    /// first one the system lists. Bold and italic are derived from it when drawing.
    static func regularFace(of members: [[Any]]) -> String? {
        let preferred = ["regular", "book", "roman", "normal", "medium"]
        for style in preferred {
            if let match = members.first(where: { ($0.count > 1 ? ($0[1] as? String)?.lowercased() : nil) == style }),
               let name = match.first as? String { return name }
        }
        return members.first?.first as? String
    }
}
