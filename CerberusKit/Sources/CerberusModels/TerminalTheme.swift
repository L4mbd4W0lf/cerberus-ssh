import Foundation

/// An sRGB colour, kept as plain bytes so themes are pure values.
public struct RGB: Sendable, Equatable, Hashable, Codable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// `0xRRGGBB`.
    public init(hex: UInt32) {
        self.init(red: UInt8((hex >> 16) & 0xff), green: UInt8((hex >> 8) & 0xff), blue: UInt8(hex & 0xff))
    }

    public var hex: UInt32 { (UInt32(red) << 16) | (UInt32(green) << 8) | UInt32(blue) }

    /// `#RRGGBB`.
    public var hexString: String { String(format: "#%06X", hex) }

    /// WCAG relative luminance, 0 (black) to 1 (white).
    public var luminance: Double {
        func channel(_ value: UInt8) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// WCAG contrast ratio against `other`, 1 (none) to 21 (black on white).
    public func contrast(with other: RGB) -> Double {
        let (lighter, darker) = (max(luminance, other.luminance), min(luminance, other.luminance))
        return (lighter + 0.05) / (darker + 0.05)
    }
}

/// How the cursor is drawn.
public enum TerminalCursorStyle: String, Sendable, CaseIterable, Codable {
    case blinkBlock, steadyBlock, blinkUnderline, steadyUnderline, blinkBar, steadyBar

    public var displayName: String {
        switch self {
        case .blinkBlock: "Block, blinking"
        case .steadyBlock: "Block"
        case .blinkUnderline: "Underline, blinking"
        case .steadyUnderline: "Underline"
        case .blinkBar: "Bar, blinking"
        case .steadyBar: "Bar"
        }
    }

    /// The same shape without the blink, for when the person has asked to reduce motion.
    public var steady: TerminalCursorStyle {
        switch self {
        case .blinkBlock: .steadyBlock
        case .blinkUnderline: .steadyUnderline
        case .blinkBar: .steadyBar
        default: self
        }
    }

    /// This style, steadied when `reduceMotion` is on.
    public func respectingReduceMotion(_ reduceMotion: Bool) -> TerminalCursorStyle { reduceMotion ? steady : self }
}

/// A terminal colour scheme: the 16 ANSI colours plus background, foreground, cursor and
/// selection.
public struct TerminalTheme: Identifiable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var isDark: Bool
    public var background: RGB
    public var foreground: RGB
    public var cursor: RGB
    public var selection: RGB
    /// Exactly 16 colours: 0–7 normal, 8–15 bright.
    public var ansi: [RGB]

    /// The colour of text that is selected. The terminal paints the selection as a block of `selection`, and
    /// its own default for the text on it is black, which cannot be read on a dark theme's selection. The
    /// first of the theme's own foreground, brightest and darkest colours, white and black that reads well on it
    /// (4.5:1), or else whichever reads best.
    public var selectedText: RGB {
        let candidates = [foreground, ansi[15], ansi[0], RGB(red: 255, green: 255, blue: 255), RGB(red: 0, green: 0, blue: 0)]
        return candidates.first { $0.contrast(with: selection) >= 4.5 }
            ?? candidates.max { $0.contrast(with: selection) < $1.contrast(with: selection) }!
    }

    public init(
        id: String, name: String, isDark: Bool,
        background: UInt32, foreground: UInt32, cursor: UInt32, selection: UInt32,
        ansi: [UInt32]
    ) {
        precondition(ansi.count == 16, "a theme needs exactly 16 ANSI colours")
        self.id = id
        self.name = name
        self.isDark = isDark
        self.background = RGB(hex: background)
        self.foreground = RGB(hex: foreground)
        self.cursor = RGB(hex: cursor)
        self.selection = RGB(hex: selection)
        self.ansi = ansi.map(RGB.init(hex:))
    }
}

/// The bundled themes: Cerberus Dark and Light, Solarized, Nord and Dracula.
public enum ThemeCatalog {
    public static let defaultID = "cerberus-dark"

    public static let all: [TerminalTheme] = [cerberusDark, cerberusLight, solarizedDark, solarizedLight, nord, dracula]

    /// The theme with `id`, or the default when `id` is nil or unknown (a theme that was
    /// removed in a later version must never leave a terminal without colours).
    public static func theme(id: String?, custom: [TerminalTheme] = []) -> TerminalTheme {
        all.first { $0.id == id } ?? custom.first { $0.id == id } ?? all.first { $0.id == defaultID }!
    }

    /// The light or dark version of a theme that has both: Cerberus and Solarized. Nord and Dracula have one look only.
    private static let counterparts: [String: String] = [
        "cerberus-dark": "cerberus-light", "cerberus-light": "cerberus-dark",
        "solarized-dark": "solarized-light", "solarized-light": "solarized-dark",
    ]

    /// `theme` as it should look when the terminal follows the system: itself when it already matches
    /// (`systemIsDark`), its other version when it has one, and otherwise itself again, so a theme with no
    /// light or dark version keeps the look that was chosen.
    public static func following(_ theme: TerminalTheme, systemIsDark: Bool) -> TerminalTheme {
        guard theme.isDark != systemIsDark, let other = counterparts[theme.id],
              let match = all.first(where: { $0.id == other }) else { return theme }
        return match
    }

    /// Whether a theme has a version for the other appearance.
    public static func hasCounterpart(_ theme: TerminalTheme) -> Bool { counterparts[theme.id] != nil }

    /// The setting that makes terminals follow the system's light or dark appearance (a preference of this
    /// Mac, kept in the defaults, not in the catalogue).
    public static let followSystemKey = "terminalThemeFollowsSystem"

    /// A host's own theme if it has one, otherwise the app-wide default.
    public static func resolve(hostThemeID: String?, defaultThemeID: String?, custom: [TerminalTheme] = []) -> TerminalTheme {
        if let hostThemeID, all.contains(where: { $0.id == hostThemeID }) || custom.contains(where: { $0.id == hostThemeID }) {
            return theme(id: hostThemeID, custom: custom)
        }
        return theme(id: defaultThemeID, custom: custom)
    }

    public static let cerberusDark = TerminalTheme(
        id: "cerberus-dark", name: "Cerberus Dark", isDark: true,
        background: 0x14161B, foreground: 0xD7DAE0, cursor: 0x5FB3FF, selection: 0x355FBA,
        ansi: [0x1C1E24, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF,
               0x5C6370, 0xEF7A84, 0xA9D38A, 0xF0CF8E, 0x74BDF8, 0xD28AE9, 0x6CC6D2, 0xFFFFFF]
    )

    public static let cerberusLight = TerminalTheme(
        id: "cerberus-light", name: "Cerberus Light", isDark: false,
        background: 0xFAFAFA, foreground: 0x383A42, cursor: 0x4078F2, selection: 0xC4D4F8,
        ansi: [0x383A42, 0xE45649, 0x50A14F, 0xC18401, 0x4078F2, 0xA626A4, 0x0184BC, 0xA0A1A7,
               0x696C77, 0xE06C75, 0x62B160, 0xD19A12, 0x5588F5, 0xB846B6, 0x1D9BD0, 0xFFFFFF]
    )

    public static let solarizedDark = TerminalTheme(
        id: "solarized-dark", name: "Solarized Dark", isDark: true,
        background: 0x002B36, foreground: 0x839496, cursor: 0x93A1A1, selection: 0x166390,
        ansi: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
               0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3]
    )

    public static let solarizedLight = TerminalTheme(
        id: "solarized-light", name: "Solarized Light", isDark: false,
        background: 0xFDF6E3, foreground: 0x657B83, cursor: 0x586E75, selection: 0xC3D9DE,
        ansi: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
               0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3]
    )

    public static let nord = TerminalTheme(
        id: "nord", name: "Nord", isDark: true,
        background: 0x2E3440, foreground: 0xD8DEE9, cursor: 0xD8DEE9, selection: 0x465B77,
        ansi: [0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0,
               0x4C566A, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x8FBCBB, 0xECEFF4]
    )

    public static let dracula = TerminalTheme(
        id: "dracula", name: "Dracula", isDark: true,
        background: 0x282A36, foreground: 0xF8F8F2, cursor: 0xF8F8F2, selection: 0x55618B,
        ansi: [0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
               0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF]
    )
}
