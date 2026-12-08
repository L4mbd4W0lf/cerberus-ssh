#if os(macOS)
import AppKit
import SwiftTerm

/// Lets the UI tests read what a terminal shows.
///
/// A terminal is drawn by hand, so the accessibility tree has nothing in it for the tests to read. When the app is
/// the build the UI tests drive (it sets ``exposesScreenText``; no other build does), each terminal presents itself
/// as a text area labelled "Terminal" whose value is the text on its screen (the rows in view, not the scrollback,
/// as a person sees it). Everywhere else the
/// terminal stays invisible to accessibility clients, because what is on a terminal can be secret.
public enum TerminalUITestSupport {
    @MainActor public static var exposesScreenText = false
}

extension GuardedTerminalView {
    /// The rows in view as text, one line per row with trailing blanks trimmed, or `nil` if SwiftTerm's terminal
    /// cannot be found.
    ///
    /// SwiftTerm keeps its `Terminal` in an internal property of the view and offers no way to read it from outside,
    /// so it is found by reflection. SwiftTerm is pinned to an exact version; if an update moves the property this
    /// returns `nil` and the tests that read the terminal fail loudly.
    func screenTextForUITests() -> String? {
        var mirror: Mirror? = Mirror(reflecting: self)
        while let current = mirror {
            for child in current.children where child.label == "terminal" {
                guard let terminal = child.value as? Terminal else { continue }
                return terminal.terminalLock.withLock {
                    (0..<terminal.rows)
                        .map { terminal.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }
                        .joined(separator: "\n") + "\n"
                }
            }
            mirror = current.superclassMirror
        }
        return nil
    }
}
#endif
