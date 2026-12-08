#if os(macOS)
import SwiftUI
import AppKit
import SwiftTerm
import CerberusSSHCore
import CerberusModels

/// Switches for how a terminal behaves: what it may do with the clipboard, and how some keys are sent.
public struct TerminalBehavior: Equatable, Sendable {
    /// Ask before pasting text that contains a newline.
    public var confirmMultilinePaste: Bool
    /// Let remote programs write to the local clipboard (OSC 52). Off by default: a
    /// compromised or hostile server could otherwise replace what you copy.
    public var allowRemoteClipboardWrite: Bool
    /// Copy the selected text to the clipboard as soon as a mouse selection is made.
    public var copyOnSelect: Bool
    /// Send Option+←/→ as the word motions `ESC b` / `ESC f` (see ``OptionArrowKeys``). Experimental, so off
    /// by default: SwiftTerm's own xterm form is sent instead.
    public var optionArrowWordJump: Bool

    public init(
        confirmMultilinePaste: Bool = true,
        allowRemoteClipboardWrite: Bool = false,
        copyOnSelect: Bool = true,
        optionArrowWordJump: Bool = false
    ) {
        self.confirmMultilinePaste = confirmMultilinePaste
        self.allowRemoteClipboardWrite = allowRemoteClipboardWrite
        self.copyOnSelect = copyOnSelect
        self.optionArrowWordJump = optionArrowWordJump
    }
}

/// A terminal view that can stop a paste before it reaches the session.
///
/// SwiftTerm sanitises pastes (bracketed paste, control bytes) but, when the remote program
/// has not asked for bracketed paste, still sends a multi-line paste, so each line would run
/// the moment it arrives. Asking first is the only protection against that.
final class GuardedTerminalView: TerminalView {
    /// Returns whether the paste may go ahead, given what is pasted and how many panes it will reach.
    var confirmPaste: ((PasteAnalysis, Int) -> Bool)?
    /// Told, after this pane has pasted, what was pasted, so the other panes of a broadcast group can paste it too.
    var onPaste: ((String) -> Void)?
    /// How many panes a paste here reaches, this one included.
    var pastePaneCount = 1
    var behavior = TerminalBehavior()
    /// Told, with the number of characters, when a selection has just been copied by copy-on-select.
    var onSelectionCopied: ((Int) -> Void)?

    /// The host's own right-click items, asked for each time the menu is opened so their
    /// titles and enabled states are current.
    var extraMenuEntries: () -> [TerminalMenuEntry] = { [] }

    /// Told when the view has been put in a window. A terminal is made before it has one, so a request to focus it
    /// made then has nowhere to go; this is the moment to make it again.
    var onWindowAttach: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.onWindowAttach?() } }
    }

    /// Right-click (when the program is not itself using the mouse) opens the menu.
    override func menu(for event: NSEvent) -> NSMenu? {
        makeContextMenu(extra: extraMenuEntries())
    }

    /// Lets go of every callback the host gave this view (they capture the session that owns the view).
    func releaseCallbacks() {
        confirmPaste = nil
        onPaste = nil
        onSelectionCopied = nil
        extraMenuEntries = { [] }
        onWindowAttach = nil
    }

    // The terminal is an accessibility element only for the UI tests: see ``TerminalUITestSupport``.
    override func isAccessibilityElement() -> Bool { TerminalUITestSupport.exposesScreenText || super.isAccessibilityElement() }
    override func accessibilityRole() -> NSAccessibility.Role? {
        TerminalUITestSupport.exposesScreenText ? .textArea : super.accessibilityRole()
    }
    override func accessibilityLabel() -> String? { TerminalUITestSupport.exposesScreenText ? "Terminal" : super.accessibilityLabel() }
    override func accessibilityValue() -> Any? {
        TerminalUITestSupport.exposesScreenText ? (screenTextForUITests() ?? "") : super.accessibilityValue()
    }

    /// Releasing the mouse after selecting text copies it, when Settings ▸ Behaviour says to.
    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if behavior.copyOnSelect, selectionActive, let text = getSelection(), !text.isEmpty {
            copy(self)
            onSelectionCopied?(text.count)
        }
    }

    /// A paste is handed on to the other panes by `onPaste`, not seen as input in `send`: SwiftTerm delivers a
    /// paste's bytes to `send` on a later turn of the main queue, when nothing can tell them from the terminal's
    /// own protocol replies. Asks once for every pane it will reach.
    @objc override func paste(_ sender: Any) {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        let analysis = PasteGuard.analyse(text)
        if analysis.requiresConfirmation(confirmMultiline: behavior.confirmMultilinePaste),
           let confirmPaste, !confirmPaste(analysis, pastePaneCount) {
            return
        }
        super.paste(sender)
        if !text.isEmpty { onPaste?(text) }
    }
}

/// A terminal attached to a live SSH channel.
///
/// The initialiser takes a ``TerminalTransport``, never a command or a path. There
/// is no code path in this view that can start a local process.
///
/// The view does not own the session: dismantling it stops rendering but leaves the
/// connection running, so a session survives its view being hidden or replaced.
/// Passing a different transport (a reconnect) rebinds the same emulator, which
/// keeps its scrollback.
public struct TerminalSessionView: NSViewRepresentable {
    private let host: TerminalHost?
    private let transport: any TerminalTransport
    private let appearance: TerminalAppearance
    private let behavior: TerminalBehavior
    private let onInput: (([UInt8]) -> Void)?
    private let onPaste: ((String) -> Void)?
    private let pastePaneCount: Int
    private let isFocused: Bool
    private let onFocus: () -> Void
    private let onTitleChange: (String) -> Void
    private let menuEntries: () -> [TerminalMenuEntry]
    private let onSelectionCopied: (Int) -> Void

    /// - Parameter onInput: called with what the user typed (not pasted), for mirroring to other panes.
    /// - Parameter onPaste: called with what the user pasted, once they have confirmed it, for the other panes of a
    ///   broadcast group to paste with ``TerminalHost/paste(_:)``.
    /// - Parameter pastePaneCount: how many panes a paste reaches, this one included, for the confirmation to say.
    /// - Parameter onSelectionCopied: called with the character count after copy-on-select copies text.
    /// - Parameter menuEntries: extra items for the right-click menu, after the standard
    ///   ones (copy, paste, select all, find).
    public init(
        host: TerminalHost? = nil,
        transport: any TerminalTransport,
        appearance: TerminalAppearance = TerminalAppearance(),
        behavior: TerminalBehavior = TerminalBehavior(),
        onInput: (([UInt8]) -> Void)? = nil,
        onPaste: ((String) -> Void)? = nil,
        pastePaneCount: Int = 1,
        isFocused: Bool = true,
        onFocus: @escaping () -> Void = {},
        menuEntries: @escaping () -> [TerminalMenuEntry] = { [] },
        onSelectionCopied: @escaping (Int) -> Void = { _ in },
        onTitleChange: @escaping (String) -> Void = { _ in }
    ) {
        self.menuEntries = menuEntries
        self.onSelectionCopied = onSelectionCopied
        self.host = host
        self.transport = transport
        self.appearance = appearance
        self.behavior = behavior
        self.onInput = onInput
        self.onPaste = onPaste
        self.pastePaneCount = pastePaneCount
        self.isFocused = isFocused
        self.onFocus = onFocus
        self.onTitleChange = onTitleChange
    }

    public func makeCoordinator() -> TerminalCoordinator {
        if let existing = host?.coordinator {
            existing.onTitleChange = onTitleChange
            return existing
        }
        let coordinator = TerminalCoordinator(transport: transport, onTitleChange: onTitleChange, onFocus: onFocus)
        if let host { coordinator.isHosted = true; host.coordinator = coordinator }
        return coordinator
    }

    public func makeNSView(context: Context) -> TerminalView {
        // The pane is being shown somewhere new (split, moved to a tab or a window): bring the same emulator,
        // with everything it has already received, instead of starting an empty one.
        if let existing = host?.view {
            context.coordinator.attach(to: existing)
            return existing
        }
        let view = GuardedTerminalView(frame: .init(x: 0, y: 0, width: 640, height: 400))
        view.confirmPaste = { [weak view] analysis, panes in
            TerminalPasteConfirmation.ask(analysis, paneCount: panes, window: view?.window)
        }
        view.behavior = behavior
        view.extraMenuEntries = menuEntries
        view.onSelectionCopied = onSelectionCopied
        context.coordinator.behavior = behavior
        view.terminalDelegate = context.coordinator
        view.onWindowAttach = { [weak view, weak coordinator = context.coordinator] in
            if let view { coordinator?.windowAttached(view) }
        }
        appearance.apply(to: view)
        context.coordinator.appliedAppearance = appearance
        context.coordinator.attach(to: view)
        host?.view = view
        return view
    }

    public func updateNSView(_ view: TerminalView, context: Context) {
        if context.coordinator.appliedAppearance != appearance {
            appearance.apply(to: view)
            context.coordinator.appliedAppearance = appearance
        }
        // Idempotent; puts the event monitors back if a move had just taken them away.
        context.coordinator.attach(to: view)
        context.coordinator.behavior = behavior
        context.coordinator.onInput = onInput
        (view as? GuardedTerminalView)?.behavior = behavior
        (view as? GuardedTerminalView)?.onPaste = onPaste
        (view as? GuardedTerminalView)?.pastePaneCount = pastePaneCount
        (view as? GuardedTerminalView)?.extraMenuEntries = menuEntries
        (view as? GuardedTerminalView)?.onSelectionCopied = onSelectionCopied
        context.coordinator.onFocus = onFocus
        context.coordinator.focusIfNeeded(isFocused, view: view)
        context.coordinator.rebindIfNeeded(to: transport)
    }

    public static func dismantleNSView(_ view: TerminalView, coordinator: TerminalCoordinator) {
        if coordinator.isHosted { coordinator.viewLeft(view) } else { coordinator.detach() }
    }
}

/// Keeps a session's terminal (the emulator with its scrollback, and what feeds it) for as long as the session
/// lives, so showing the session in a different place does not start the terminal over. The views that show it
/// come and go; this stays.
@MainActor
public final class TerminalHost {
    var view: TerminalView?
    var coordinator: TerminalCoordinator?
    public init() {}

    /// Pastes text that was confirmed in another pane, encoded for this terminal: bracketed or not, as the
    /// program running here has asked. Returns `false` if the terminal has never been shown, so there is
    /// nothing to paste into.
    @discardableResult
    public func paste(_ text: String) -> Bool {
        guard let view else { return false }
        view.pasteText(text)
        return true
    }

    /// The session is over. The session holds this host, this host holds the terminal view, and the view's callbacks hold
    /// the session, so nothing would ever let any of them go. This stops the terminal's work and lets go of the view,
    /// the coordinator and every callback, so the session, the view and its scrollback can be freed.
    public func tearDown() {
        coordinator?.detach()
        (view as? GuardedTerminalView)?.releaseCallbacks()
        view?.terminalDelegate = nil
        view = nil
        coordinator = nil
    }
}

/// Bridges SwiftTerm's `TerminalViewDelegate` to the SSH transport.
///
/// Output is pulled, not pushed: the transport signals that bytes are waiting and
/// this coordinator drains them in bounded slices on the main actor, yielding
/// between slices so rendering keeps up. Because the transport stops reading from
/// the server while its buffer is full, a flood of output slows the remote end
/// down rather than dropping bytes or beachballing the UI.
@MainActor
public final class TerminalCoordinator: NSObject, TerminalViewDelegate {
    private var transport: any TerminalTransport
    var onTitleChange: (String) -> Void
    /// True when a `TerminalHost` keeps this coordinator and its view past the view being shown or hidden.
    var isHosted = false
    private weak var view: TerminalView?
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    /// True for the duration of one key event aimed at this terminal.
    private var keyEventInFlight = false
    private var wasFocused = false
    /// A pane that should have the keyboard and has not been given it yet.
    private var focusPending = false

    /// What was last applied to the view, so an unchanged appearance costs nothing.
    var appliedAppearance: TerminalAppearance?

    /// Told when the user clicks into this terminal, so a split layout can follow.
    var onFocus: () -> Void
    private var pump: Task<Void, Never>?
    private var resizeDebounce: Task<Void, Never>?
    private var lastSize: TerminalSize?

    /// Window-change is debounced at ~50 ms.
    private let resizeDelay: Duration = .milliseconds(50)
    private let sliceBytes = 64 * 1024

    public private(set) var lastState: ConnectionState = .idle


    var behavior = TerminalBehavior()

    /// Called with what the user typed (and only that), for mirroring to other panes while
    /// broadcasting. Pastes go to the other panes through `GuardedTerminalView.onPaste`.
    var onInput: (([UInt8]) -> Void)?
    private var warnedAboutBlockedClipboard = false
    private var reportedSendFailure = false

    init(transport: any TerminalTransport, onTitleChange: @escaping (String) -> Void, onFocus: @escaping () -> Void = {}) {
        self.transport = transport
        self.onTitleChange = onTitleChange
        self.onFocus = onFocus
    }

    /// Gives the keyboard to this terminal when its pane becomes the focused one.
    /// Only acts on the transition, so it never fights the user for first responder.
    func focusIfNeeded(_ focused: Bool, view: TerminalView) {
        if focused && !wasFocused { focusPending = true }
        wasFocused = focused
        giveKeyboard(to: view)
    }

    /// The view has just been put in a window: a pane that is meant to have the keyboard takes it now (a new
    /// tab's terminal is made before it is in any window, so its first request could not be carried out).
    func windowAttached(_ view: TerminalView) {
        if wasFocused { focusPending = true }
        giveKeyboard(to: view)
    }

    private func giveKeyboard(to view: TerminalView) {
        guard focusPending, let window = view.window else { return }   // kept until there is a window
        focusPending = false
        if window.firstResponder !== view { window.makeFirstResponder(view) }
    }

    /// Panes of hidden tabs sit underneath the visible ones, in the same place, and
    /// are inside the same window. A click must count for the terminal that is
    /// actually under the pointer, not for every terminal whose frame contains it.
    private func isTopmost(_ view: NSView, at windowPoint: NSPoint) -> Bool {
        guard !view.isHiddenOrHasHiddenAncestor,
              let hit = view.window?.contentView?.hitTest(windowPoint) else { return false }
        return hit === view || hit.isDescendant(of: view)
    }

    /// Marks a key event as user input while it is delivered. `keyDown` can't be overridden
    /// from outside SwiftTerm, so a monitor flags the event just before it is dispatched; the
    /// view handles it synchronously, and the flag is cleared once that dispatch has finished.
    /// For the same reason, Option+←/→ are answered here when ``TerminalBehavior/optionArrowWordJump`` is on
    /// (see ``OptionArrowKeys``) and never reach the view.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, let view = self.view, event.window === view.window,
                      view.window?.firstResponder === view else { return false }
                self.keyEventInFlight = true
                DispatchQueue.main.async { self.keyEventInFlight = false }
                guard self.behavior.optionArrowWordJump, let bytes = OptionArrowKeys.bytes(
                    key: event.charactersIgnoringModifiers,
                    modifiers: event.modifierFlags,
                    optionAsMeta: view.optionAsMetaKey,
                    keyboardProtocolActive: !view.keyboardEnhancementFlags.isEmpty,
                    composing: view.hasMarkedText()
                ) else { return false }
                view.send(data: bytes[...])
                return true
            }
            return handled ? nil : event
        }
    }

    private func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, let view = self.view, event.window === view.window,
               view.bounds.contains(view.convert(event.locationInWindow, from: nil)),
               self.isTopmost(view, at: event.locationInWindow) {
                self.onFocus()
            }
            return event
        }
    }

    func attach(to view: TerminalView) {
        self.view = view
        installMouseMonitor()
        installKeyMonitor()
        // A hosted terminal's pump never stopped, and a stream can only be read once.
        if pump == nil { startPump() }
    }

    /// The view was taken out of the window it was in. A move to another place makes the new view's `attach`
    /// run around now, so look again a moment later; if it is still in no window, stop listening for events.
    /// The pump keeps going, so output that arrives meanwhile is kept in the emulator.
    func viewLeft(_ left: TerminalView) {
        Task { @MainActor [weak self, weak left] in
            guard let self, let left, left.superview == nil else { return }
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }

    /// Stops rendering. Deliberately does **not** disconnect the session.
    func detach() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        pump?.cancel()
        pump = nil
        resizeDebounce?.cancel()
        resizeDebounce = nil
    }

    /// Points this emulator at a new connection, keeping its scrollback.
    func rebindIfNeeded(to newTransport: any TerminalTransport) {
        guard (newTransport as AnyObject) !== (transport as AnyObject) else { return }
        pump?.cancel()
        transport = newTransport
        writeNotice("\r\n[reconnecting]\r\n")
        startPump()
        if let size = lastSize {
            scheduleResize(cols: size.columns, rows: size.rows, immediately: true)
        }
    }

    private func startPump() {
        pump?.cancel()
        let transport = transport
        pump = Task { [weak self] in
            for await event in transport.events {
                guard let self, !Task.isCancelled else { return }
                await self.handle(event, from: transport)
            }
            // The stream ends at teardown; drain whatever the remote sent last.
            await self?.flush(transport)
        }
    }

    private func handle(_ event: TerminalEvent, from transport: any TerminalTransport) async {
        switch event {
        case .outputAvailable:
            await flush(transport)

        case .stateChanged(let state):
            lastState = state
            if case .disconnected(let reason) = state, reason != .userInitiated {
                await flush(transport)
                writeNotice("\r\n[\(describe(reason).replacingOccurrences(of: "\n", with: "\r\n"))]\r\n")
            }

        case .banner(let message):
            view?.feed(text: message.replacingOccurrences(of: "\n", with: "\r\n"))

        case .exit(let status):
            await flush(transport)
            writeNotice("\r\n[session ended, exit status \(status)]\r\n")

        case .failed(let message):
            writeNotice("\r\n[\(message)]\r\n")

        case .authenticationAttempt, .hostKeyDecision, .diagnostic:
            break
        }
    }

    /// Drains the transport's buffer in slices, yielding between them.
    private func flush(_ transport: any TerminalTransport) async {
        while !Task.isCancelled {
            let slice = transport.output.drain(limit: sliceBytes)
            if slice.isEmpty { return }
            view?.feed(byteArray: slice[...])
            await Task.yield()
        }
    }

    /// App-generated text, visually distinguished from remote output.
    private func writeNotice(_ text: String) {
        view?.feed(text: "\u{1b}[2m\(text)\u{1b}[0m")
    }

    private func describe(_ reason: DisconnectReason) -> String {
        switch reason {
        case .userInitiated: "disconnected"
        case .remoteClosed: "connection closed by remote host"
        case .timedOut: "connection timed out"
        case .keepAliveFailed: "connection lost"
        case .authenticationFailed(let detail): detail
        case .hostKeyMismatch(let pattern, let expected, let actual):
            "host key mismatch for \(pattern) — expected \(expected), got \(actual)"
        case .hostKeyRejected: "host key rejected"
        case .incompatibleServer(let detail): detail
        case .transportError(let detail): detail
        }
    }

    private func scheduleResize(cols: Int, rows: Int, immediately: Bool = false) {
        let size = TerminalSize(columns: cols, rows: rows)
        lastSize = size
        resizeDebounce?.cancel()
        resizeDebounce = Task { [weak self] in
            if !immediately {
                try? await Task.sleep(for: self?.resizeDelay ?? .milliseconds(50))
            }
            guard !Task.isCancelled, let transport = self?.transport else { return }
            do { try await transport.resize(to: size) } catch {
                CerberusLog.warning("terminal", "could not tell the server the window is now \(size.columns)x\(size.rows): \(CerberusLog.describe(error))")
            }
        }
    }

    // MARK: TerminalViewDelegate

    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        // The terminal's own protocol replies (cursor position reports and the like) leave through here too,
        // and must never be mistaken for typing and copied to other panes.
        if keyEventInFlight { onInput?(bytes) }
        let transport = transport
        Task { [weak self] in
            do {
                try await transport.send(bytes)
                await MainActor.run { self?.reportedSendFailure = false }
            } catch {
                // Typing into a closed session fails on every key: say so once, until it works again.
                await MainActor.run {
                    guard let self, !self.reportedSendFailure else { return }
                    self.reportedSendFailure = true
                    CerberusLog.warning("terminal", "input could not be sent (\(bytes.count) bytes): \(CerberusLog.describe(error))")
                }
            }
        }
    }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        scheduleResize(cols: newCols, rows: newRows)
    }

    public func setTerminalTitle(source: TerminalView, title: String) {
        onTitleChange(title)
    }

    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    public func scrolled(source: TerminalView, position: Double) {}

    /// What happens to a link that was ⌘-clicked. The app's UI tests replace it, so a test can see
    /// which link was opened without a browser being launched.
    public static var linkOpener: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Only web and mail links are opened: a terminal can print any text, so a `file:` or custom-scheme
    /// link from a server is not something a click should launch.
    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else { return }
        Self.linkOpener(url)
    }

    public func bell(source: TerminalView) {
        NSSound.beep()
    }

    public func clipboardCopy(source: TerminalView, content: Data) {
        // OSC 52: a remote program asking to replace the clipboard. Refused unless the user
        // has allowed it, because it can silently swap what they are about to paste.
        guard behavior.allowRemoteClipboardWrite else {
            if !warnedAboutBlockedClipboard {
                warnedAboutBlockedClipboard = true
                writeNotice("\r\n[a program on the server tried to change your clipboard and was blocked; see Settings ▸ Appearance]\r\n")
            }
            return
        }
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public func clipboardRead(source: TerminalView) -> Data? { nil }

    public func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities {
        []
    }

    public func kittyClipboardAvailableMimeTypes(
        source: TerminalView,
        location: KittyClipboardLocation
    ) -> [String]? { nil }

    public func kittyClipboardRead(
        source: TerminalView,
        location: KittyClipboardLocation,
        mimeType: String
    ) -> KittyClipboardReadResult? { nil }

    public func kittyClipboardWrite(
        source: TerminalView,
        location: KittyClipboardLocation,
        content: KittyClipboardWriteContent
    ) -> KittyClipboardWriteResult { .unsupported }

    public func kittyClipboardRequestPermission(
        source: TerminalView,
        request: KittyClipboardPermissionRequest
    ) -> KittyClipboardPermissionResult { .deny }

    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
#endif

