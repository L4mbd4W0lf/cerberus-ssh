#if os(macOS)
import SwiftUI
import AppKit
import SwiftTerm
import CerberusModels

/// Draws a replay. Adapts a SwiftTerm view to ``ReplaySink``.
///
/// This is *not* a session: it is fed recorded bytes and has no connection, no process and
/// no input path, so it cannot reach a server or a shell.
@MainActor
public final class ReplayTerminal: ReplaySink {
    fileprivate weak var view: TerminalView?
    /// Called when the recording changes size, so the host view can resize the frame (the
    /// terminal takes its columns and rows from its frame).
    public var onResize: ((_ columns: Int, _ rows: Int) -> Void)?
    public init() {}

    public func replayResize(columns: Int, rows: Int) {
        onResize?(columns, rows)
    }

    public func replayFeed(_ bytes: [UInt8]) {
        view?.feed(byteArray: bytes[...])
    }

    public func replayReset() {
        // RIS (full reset) plus "erase scrollback".
        view?.feed(text: "\u{1B}c\u{1B}[3J")
    }

    /// The size, in points, that fits `columns` × `rows` in `appearance`'s font.
    public static func size(columns: Int, rows: Int, appearance: TerminalAppearance) -> CGSize {
        let font = appearance.font
        let cellWidth = ceil(("W" as NSString).size(withAttributes: [.font: font]).width)
        let cellHeight = ceil(font.ascender - font.descender + font.leading)
        return CGSize(width: cellWidth * CGFloat(columns) + 16, height: cellHeight * CGFloat(rows) + 4)
    }
}

public struct LogReplayView: NSViewRepresentable {
    private let terminal: ReplayTerminal
    private let appearance: TerminalAppearance

    public init(terminal: ReplayTerminal, appearance: TerminalAppearance) {
        self.terminal = terminal
        self.appearance = appearance
    }

    public func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .init(x: 0, y: 0, width: 640, height: 400))
        appearance.apply(to: view)
        terminal.view = view
        return view
    }

    public func updateNSView(_ view: TerminalView, context: Context) {
        terminal.view = view
    }
}
#endif
