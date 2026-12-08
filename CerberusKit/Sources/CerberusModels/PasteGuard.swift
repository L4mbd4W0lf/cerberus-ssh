import Foundation

/// What is about to be pasted into a terminal, and whether to stop and ask first.
/// A paste is the easiest way to run something unintended: each line of a
/// multi-line paste is executed as if typed, and hidden control characters can rewrite what a
/// line does.
public struct PasteAnalysis: Equatable, Sendable {
    /// Lines, ignoring one trailing line break (copying a single line often adds one).
    public var lineCount: Int
    public var byteCount: Int
    /// Anything below space other than tab and line breaks, or DEL: escape sequences and the like.
    public var hasControlCharacters: Bool
    /// The end marker of a bracketed paste. Text that contains it is trying to escape the
    /// bracket and make the rest look like typed input.
    public var containsBracketedPasteEnd: Bool
    /// The first lines, with control characters made visible, for the confirmation sheet.
    public var preview: String
    public var previewIsTruncated: Bool

    public var isMultiline: Bool { lineCount > 1 }

    /// Whether to ask before pasting. Hostile content always asks; plain multi-line text asks
    /// only if the user has not turned that off.
    public func requiresConfirmation(confirmMultiline: Bool) -> Bool {
        if hasControlCharacters || containsBracketedPasteEnd { return true }
        return isMultiline && confirmMultiline
    }
}

public enum PasteGuard {
    public static let bracketedPasteEnd = "\u{1B}[201~"

    public static func analyse(_ text: String, previewLines: Int = 8, previewColumns: Int = 100) -> PasteAnalysis {
        let lines = splitLines(text)

        var hasControl = false
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if (value < 0x20 && value != 0x09 && value != 0x0A && value != 0x0D) || value == 0x7F {
                hasControl = true
                break
            }
        }

        let shown = lines.prefix(previewLines).map { line -> String in
            let visible = makeVisible(line)
            return visible.count > previewColumns ? String(visible.prefix(previewColumns)) + "…" : visible
        }
        return PasteAnalysis(
            lineCount: lines.count,
            byteCount: text.utf8.count,
            hasControlCharacters: hasControl,
            containsBracketedPasteEnd: text.contains(bracketedPasteEnd),
            preview: shown.joined(separator: "\n"),
            previewIsTruncated: lines.count > previewLines
        )
    }

    /// Lines separated by `\n`, `\r\n` or `\r`, dropping one trailing break and treating empty
    /// text as no lines.
    static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines: [String] = []
        var current = ""
        var previousWasCR = false
        for character in text {
            if character == "\r\n" || character == "\n" {
                lines.append(current); current = ""; previousWasCR = false
            } else if character == "\r" {
                lines.append(current); current = ""; previousWasCR = true
            } else {
                _ = previousWasCR
                current.append(character); previousWasCR = false
            }
        }
        // `current` holds text after the last break; an empty one means a trailing break.
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    /// Control characters shown as `^X` (escape as `⎋`), so the preview can't hide them.
    static func makeVisible(_ line: String) -> String {
        var out = ""
        for scalar in line.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x1B: out += "⎋"
            case 0x09: out += "    "
            case 0x7F: out += "^?"
            case 0..<0x20: out += "^" + String(UnicodeScalar(value + 0x40)!)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
