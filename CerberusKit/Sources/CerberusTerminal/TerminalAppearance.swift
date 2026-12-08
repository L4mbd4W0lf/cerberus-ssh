#if os(macOS)
import AppKit
import SwiftTerm
import CerberusModels

/// Everything about how a terminal looks, as one comparable value, so the
/// view can tell cheaply whether anything changed.
public struct TerminalAppearance: Equatable, Sendable {
    public var theme: TerminalTheme
    /// A PostScript font name, or `systemMonospacedName` for the system's monospaced font.
    public var fontName: String
    public var fontSize: Double
    public var cursorStyle: TerminalCursorStyle
    public var scrollbackLines: Int

    public static let systemMonospacedName = "SFMono-Regular"

    public init(
        theme: TerminalTheme = ThemeCatalog.theme(id: nil),
        fontName: String = TerminalAppearance.systemMonospacedName,
        fontSize: Double = 13,
        cursorStyle: TerminalCursorStyle = .blinkBlock,
        scrollbackLines: Int = 10_000
    ) {
        self.theme = theme
        self.fontName = fontName
        self.fontSize = min(48, max(8, fontSize))
        self.cursorStyle = cursorStyle
        self.scrollbackLines = min(200_000, max(100, scrollbackLines))
    }

    /// The font to draw with, falling back to the system's monospaced font when the chosen
    /// one isn't installed (a font that was removed must never break a terminal).
    public var font: NSFont {
        let size = CGFloat(fontSize)
        if fontName != Self.systemMonospacedName, let named = NSFont(name: fontName, size: size) { return named }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    @MainActor
    func apply(to view: TerminalView) {
        view.font = font
        view.installColors(theme.ansi.map(Self.terminalColor))
        view.nativeForegroundColor = Self.nsColor(theme.foreground)
        view.nativeBackgroundColor = Self.nsColor(theme.background)
        view.caretColor = Self.nsColor(theme.cursor)
        view.selectedTextBackgroundColor = Self.nsColor(theme.selection)
        view.selectedTextForegroundColor = Self.nsColor(theme.selectedText)
        view.setCursorStyle(Self.swiftTermStyle(cursorStyle))
        view.changeScrollback(scrollbackLines)
        view.needsDisplay = true
    }

    static func nsColor(_ rgb: RGB) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255, blue: CGFloat(rgb.blue) / 255, alpha: 1)
    }

    /// SwiftTerm colours are 16 bits per channel.
    static func terminalColor(_ rgb: RGB) -> SwiftTerm.Color {
        SwiftTerm.Color(red: UInt16(rgb.red) * 257, green: UInt16(rgb.green) * 257, blue: UInt16(rgb.blue) * 257)
    }

    static func swiftTermStyle(_ style: TerminalCursorStyle) -> CursorStyle {
        switch style {
        case .blinkBlock: .blinkBlock
        case .steadyBlock: .steadyBlock
        case .blinkUnderline: .blinkUnderline
        case .steadyUnderline: .steadyUnderline
        case .blinkBar: .blinkBar
        case .steadyBar: .steadyBar
        }
    }
}
#endif
