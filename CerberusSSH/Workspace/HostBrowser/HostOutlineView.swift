import AppKit

/// The host browser's outline view: ↩ connects (or opens a folder), ← goes up to the folder above, a slow second
/// click on the name renames in place, as in Finder. The Host menu's shortcuts (⌘S, ⌘E, …) are taken earlier, by
/// ``SidebarKeyHandler``.
@MainActor
final class HostOutlineView: NSOutlineView {
    weak var controller: HostBrowserController?
    /// Set when a drag starts, so the click that began it doesn't also start a rename.
    var didBeginDrag = false
    private var pendingRename: Task<Void, Never>?
    private var windowObservers: [NSObjectProtocol] = []

    override var acceptsFirstResponder: Bool { true }

    /// Whether the window is the key one; the rows dim when it is not, as the rest of the window does.
    var isWindowActive: Bool { window?.isKeyWindow ?? true }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { cancelPendingRename() }
        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        windowObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.controller?.windowActivityDidChange() }
            })
        }
        controller?.windowActivityDidChange()
        controller?.windowDidChange()
    }

    // MARK: - Keyboard

    private static func modifiers(of event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
    }

    override func keyDown(with event: NSEvent) {
        cancelPendingRename()
        guard let controller else { return super.keyDown(with: event) }
        switch (event.specialKey, Self.modifiers(of: event)) {
        case (.carriageReturn?, []), (.enter?, []):
            controller.openSelection()
        case (.leftArrow?, []) where controller.selectParentIfCollapsed():
            break
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: - Mouse

    /// A second, slow click on the name of the only selected row renames it, as in Finder.
    override func mouseDown(with event: NSEvent) {
        cancelPendingRename()
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        let wasOnlySelection = row >= 0 && selectedRowIndexes == IndexSet(integer: row)
            && window?.isKeyWindow == true && window?.firstResponder === self
        didBeginDrag = false
        super.mouseDown(with: event)
        guard wasOnlySelection, event.clickCount == 1, Self.modifiers(of: event).isEmpty, !didBeginDrag,
              selectedRowIndexes == IndexSet(integer: row),
              let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? HostCellView,
              let field = cell.textField, field.frame.contains(cell.convert(point, from: self)),
              let item = item(atRow: row) as? HostBrowserItem
        else { return }
        pendingRename = Task { [weak self] in
            try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
            guard !Task.isCancelled, let self, !didBeginDrag, controller?.isDragging != true,
                  selectedRowIndexes == IndexSet(integer: row) else { return }
            controller?.beginRename(item)
        }
    }

    func cancelPendingRename() {
        pendingRename?.cancel()
        pendingRename = nil
    }
}
