import Foundation
import CoreGraphics

/// A theme the person made or imported, as it is written to disk (a preference of this Mac, like the sidebar's collapsed
/// groups: the stored schema is frozen and themes are not part of the catalogue).
public struct StoredTheme: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var isDark: Bool
    public var background: UInt32
    public var foreground: UInt32
    public var cursor: UInt32
    public var selection: UInt32
    public var ansi: [UInt32]

    public init(_ theme: TerminalTheme) {
        id = theme.id; name = theme.name; isDark = theme.isDark
        background = theme.background.hex; foreground = theme.foreground.hex
        cursor = theme.cursor.hex; selection = theme.selection.hex
        ansi = theme.ansi.map(\.hex)
    }

    /// nil when the stored colours are not the 16 a theme needs.
    public var theme: TerminalTheme? {
        guard ansi.count == 16, !id.isEmpty else { return nil }
        return TerminalTheme(id: id, name: name, isDark: isDark, background: background, foreground: foreground,
                             cursor: cursor, selection: selection, ansi: ansi)
    }
}

public enum CustomThemes {
    /// Ids of the themes the app ships never start with this; a custom theme's always does, so the two cannot clash.
    public static let idPrefix = "custom-"

    public static func newID() -> String { idPrefix + UUID().uuidString.lowercased() }

    public static func isCustom(_ id: String) -> Bool { id.hasPrefix(idPrefix) }

    public static func encode(_ themes: [TerminalTheme]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(themes.map(StoredTheme.init))
    }

    /// What was written, minus anything unreadable, with ids made unique and custom (a file edited by hand cannot
    /// replace a bundled theme).
    public static func decode(_ data: Data) -> [TerminalTheme] {
        guard let stored = try? JSONDecoder().decode([StoredTheme].self, from: data) else { return [] }
        var seen = Set<String>()
        return stored.compactMap { item in
            guard var theme = item.theme else { return nil }
            if !isCustom(theme.id) || seen.contains(theme.id) { theme.id = newID() }
            seen.insert(theme.id)
            return theme
        }
    }

    /// The person's themes after a backup is brought in: `current` plus the file's `imported` ones, matched by id (which
    /// hosts name, so it is kept). A theme on both sides stays as it is here unless `preferImported`; with `replacingAll`
    /// the file's themes are the whole list. A stored theme that is not a whole theme is dropped, and one whose id is
    /// not a custom id gets a new one so it cannot take a bundled theme's place.
    public static func merged(current: [TerminalTheme], imported: [StoredTheme], preferImported: Bool, replacingAll: Bool) -> [TerminalTheme] {
        var result = replacingAll ? [] : current
        for item in imported {
            guard var theme = item.theme else { continue }
            if !isCustom(theme.id) { theme.id = newID() }
            if let index = result.firstIndex(where: { $0.id == theme.id }) {
                if preferImported { result[index] = theme }
            } else {
                result.append(theme)
            }
        }
        return result
    }

    /// A copy of `theme` that can be edited: its own id, and a name that says what it is based on.
    public static func copy(of theme: TerminalTheme, named name: String? = nil) -> TerminalTheme {
        var copy = theme
        copy.id = newID()
        copy.name = name ?? theme.name + " copy"
        return copy
    }
}

/// Reads an iTerm2 colour preset (`.itermcolors`, an XML property list) into a theme.
public enum ITermColors {
    public enum ImportError: Error, LocalizedError, Equatable {
        case notAColourPreset
        case missing(String)

        public var errorDescription: String? {
            switch self {
            case .notAColourPreset: "That is not an iTerm2 colour preset (.itermcolors)."
            case .missing(let key): "The preset has no “\(key)”."
            }
        }
    }

    /// The light and dark halves of a preset that keeps separate colours for each (iTerm2's "Use Separate Colors for
    /// Light and Dark Mode"), written as `Background Color (Dark)` and so on beside the plain keys.
    enum Variant: String { case dark = "Dark", light = "Light" }

    /// Every theme in a preset: one, or two (`name (Dark)` and `name (Light)`) when it keeps separate light and dark
    /// colours. `name` is usually the file's name without its extension.
    public static func themes(from data: Data, name: String) throws -> [TerminalTheme] {
        guard let root = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            throw ImportError.notAColourPreset
        }
        let variants = [Variant.dark, .light].filter { root["Background Color (\($0.rawValue))"] != nil }
        let separate = (root["Use Separate Colors for Light and Dark Mode"] as? Bool) ?? (root["Background Color"] == nil)
        guard separate, !variants.isEmpty else { return [try theme(root, name: name, variant: nil)] }
        return try variants.map { try theme(root, name: "\(name) (\($0.rawValue))", variant: $0) }
    }

    /// The first theme in a preset (the dark one, for a preset with both).
    public static func theme(from data: Data, name: String) throws -> TerminalTheme {
        try themes(from: data, name: name)[0]
    }

    /// Reads one theme. With a `variant`, its own key is used first and the plain one when it has none; without, the
    /// plain key first, then either variant (a preset can leave the plain one out).
    private static func theme(_ root: [String: Any], name: String, variant: Variant?) throws -> TerminalTheme {
        func color(_ key: String) throws -> RGB {
            let candidates = variant.map { ["\(key) (\($0.rawValue))", key] } ?? [key, "\(key) (Dark)", "\(key) (Light)"]
            guard let entry = candidates.lazy.compactMap({ root[$0] as? [String: Any] }).first else { throw ImportError.missing(key) }
            func component(_ name: String) throws -> Double {
                guard let value = (entry[name] as? NSNumber)?.doubleValue else { throw ImportError.missing("\(key) / \(name)") }
                return value
            }
            return sRGB(red: try component("Red Component"), green: try component("Green Component"),
                        blue: try component("Blue Component"), space: entry["Color Space"] as? String)
        }

        let background = try color("Background Color"), foreground = try color("Foreground Color")
        let ansi = try (0..<16).map { try color("Ansi \($0) Color") }
        // Presets from older iTerm versions have no cursor or selection colour.
        let cursor = (try? color("Cursor Color")) ?? foreground
        let selection = (try? color("Selection Color")) ?? mix(background, foreground, 0.3)

        func hex(_ rgb: RGB) -> UInt32 { rgb.hex }
        return TerminalTheme(
            id: CustomThemes.newID(), name: name, isDark: background.luminance < 0.18,
            background: hex(background), foreground: hex(foreground), cursor: hex(cursor), selection: hex(selection),
            ansi: ansi.map(hex)
        )
    }

    /// A colour in the space the preset names, as sRGB. iTerm2 writes "sRGB", "P3" or "Calibrated" (AppKit's calibrated
    /// RGB, which is Generic RGB), and treats a colour with no space as calibrated, as presets from before it wrote one are.
    static func sRGB(red: Double, green: Double, blue: Double, space: String?) -> RGB {
        func byte(_ value: Double) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }
        let source: CFString? = switch space {
        case "sRGB": nil
        case "P3": CGColorSpace.displayP3
        default: "kCGColorSpaceGenericRGB" as CFString   // CGColorSpace.genericRGB is unavailable in Swift
        }
        guard let source, let from = CGColorSpace(name: source), let to = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = CGColor(colorSpace: from, components: [red, green, blue, 1])?
                .converted(to: to, intent: .defaultIntent, options: nil),
              let c = converted.components, c.count >= 3
        else { return RGB(red: byte(red), green: byte(green), blue: byte(blue)) }
        return RGB(red: byte(c[0]), green: byte(c[1]), blue: byte(c[2]))
    }

    private static func mix(_ a: RGB, _ b: RGB, _ amount: Double) -> RGB {
        func channel(_ x: UInt8, _ y: UInt8) -> UInt8 { UInt8((Double(x) * (1 - amount) + Double(y) * amount).rounded()) }
        return RGB(red: channel(a.red, b.red), green: channel(a.green, b.green), blue: channel(a.blue, b.blue))
    }
}
