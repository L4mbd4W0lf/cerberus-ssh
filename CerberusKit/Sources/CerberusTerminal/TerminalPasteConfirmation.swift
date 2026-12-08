#if os(macOS)
import AppKit
import CerberusModels

/// The "are you sure you want to paste this?" alert.
@MainActor
enum TerminalPasteConfirmation {
    /// `true` if the user chose to paste. `paneCount` is how many panes the paste goes to (more than one while
    /// broadcasting); the user is asked once for all of them.
    static func ask(_ analysis: PasteAnalysis, paneCount: Int = 1, window: NSWindow?) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = analysis.hasControlCharacters || analysis.containsBracketedPasteEnd ? .critical : .warning

        if analysis.containsBracketedPasteEnd {
            alert.messageText = "This text tries to escape the terminal's paste protection"
            alert.informativeText = "It contains a hidden sequence that makes what follows look like typed input. Only paste it if you trust where it came from."
        } else if analysis.hasControlCharacters {
            alert.messageText = "This text contains hidden control characters"
            alert.informativeText = "Control characters can change what a command does. They are removed before pasting, but check the text first."
        } else {
            let lines = analysis.lineCount
            alert.messageText = paneCount > 1 ? "Paste \(lines) lines into \(paneCount) panes?" : "Paste \(lines) lines?"
            alert.informativeText = "Each line may run as soon as it arrives. Check the text before pasting."
        }
        if paneCount > 1, analysis.hasControlCharacters || analysis.containsBracketedPasteEnd {
            alert.informativeText += " It will be pasted into all \(paneCount) broadcasting panes."
        }

        let preview = NSTextField(wrappingLabelWithString: analysis.preview + (analysis.previewIsTruncated ? "\n…" : ""))
        preview.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        preview.isSelectable = true
        preview.frame = NSRect(x: 0, y: 0, width: 440, height: min(180, CGFloat(18 * max(2, min(analysis.preview.split(separator: "\n").count + 1, 10)))))
        alert.accessoryView = preview

        alert.addButton(withTitle: paneCount > 1 ? "Paste into \(paneCount) Panes" : "Paste")
        alert.addButton(withTitle: "Cancel")
        // The safe answer is the default one for hostile content.
        if analysis.hasControlCharacters || analysis.containsBracketedPasteEnd {
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\r"
        }
        return alert.runModal() == .alertFirstButtonReturn
    }
}
#endif
