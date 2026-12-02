import AppKit
import UniformTypeIdentifiers
import CerberusModels

/// One row of the outline view. The outline view knows rows by object, so an item lives as long as its row stays
/// under the same folder; a row that moves to another folder gets a new item.
@MainActor
final class HostBrowserItem: NSObject {
    let id: UUID
    var row: HostBrowserRow
    var children: [HostBrowserItem] = []

    init(row: HostBrowserRow) {
        self.id = row.id
        self.row = row
        super.init()
        children = row.children.map(HostBrowserItem.init(row:))
    }

    var isFolder: Bool { row.isFolder }
}

/// Drives the host browser's outline view from the rows ``HostBrowser`` hands it, the way a file browser drives its
/// own from a file catalogue.
///
/// Each change to the rows becomes the smallest set of row removals, moves and insertions in one update block, so the
/// selection, the open folders and the scroll position survive a host being added, renamed or resorted.
@MainActor
final class HostBrowserController: NSObject {
    let outlineView: HostOutlineView
    var actions = HostBrowserActions()
    var onSelectionChange: (Set<UUID>) -> Void = { _ in }
    /// Nil while the folders' state is not saved (filtering, or a flat list).
    var onCollapsedChange: ((Set<UUID>) -> Void)?
    var collapsesSubfolders = true
    var allowsReordering = false

    private let root = HostBrowserItem(row: HostBrowserRow(
        id: UUID(), kind: .folder, title: "", editableName: "", tooltip: "", accessibilityLabel: ""
    ))
    private var items: [UUID: HostBrowserItem] = [:]
    private var rows: [HostBrowserRow]?
    /// Which folders are closed; nil opens all of them.
    private var collapsed: Set<UUID>?
    /// Nonzero while the controller changes the outline view itself, so the change is not reported back.
    private var programmaticChanges = 0
    /// The folder being closed, while the notifications for the folders inside it arrive.
    private var collapsing: (item: HostBrowserItem, withChildren: Bool)?
    private var pendingFocus: (() -> Void)?
    /// The inline rename in progress.
    var renaming: (item: HostBrowserItem, field: NSTextField)?
    /// The rows being dragged from this outline view.
    private var draggedIDs: [UUID] = []
    /// Closed folders whose rows changed during an update, to reload once the update block has ended.
    private var pendingReloads: [HostBrowserItem] = []

    static let pasteboardType = NSPasteboard.PasteboardType(UTType.sidebarNode.identifier)

    override init() {
        outlineView = HostOutlineView()
        super.init()
        configureOutlineView()
    }

    /// Stops answering the outline view, when the view goes away.
    func invalidate() {
        outlineView.dataSource = nil
        outlineView.delegate = nil
        outlineView.controller = nil
    }

    private func configureOutlineView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.rowSizeStyle = .default
        outlineView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outlineView.backgroundColor = .clear
        outlineView.allowsMultipleSelection = true
        outlineView.allowsEmptySelection = true
        outlineView.allowsTypeSelect = true
        outlineView.autosaveExpandedItems = false
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.controller = self
        outlineView.target = self
        outlineView.doubleAction = #selector(doubleClicked(_:))
        outlineView.registerForDraggedTypes([Self.pasteboardType])
        outlineView.draggingDestinationFeedbackStyle = .sourceList
        outlineView.setDraggingSourceOperationMask(.move, forLocal: true)
        outlineView.setDraggingSourceOperationMask([], forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu
        // How the keyboard shortcuts (``SidebarKeyHandler``) and the file tab's keys tell the sidebar has the keyboard.
        outlineView.identifier = SidebarMarker.identifier
        outlineView.setAccessibilityLabel("Sidebar")
    }

    // MARK: - Items

    func item(_ item: Any?) -> HostBrowserItem {
        (item as? HostBrowserItem) ?? root
    }

    /// `nil` for the root, as the outline view expects.
    private func outlineItem(_ item: HostBrowserItem) -> HostBrowserItem? {
        item === root ? nil : item
    }

    var selectedItems: [HostBrowserItem] {
        outlineView.selectedRowIndexes.compactMap { outlineView.item(atRow: $0) as? HostBrowserItem }
    }

    private var selectedIDs: Set<UUID> { Set(selectedItems.map(\.id)) }

    /// The selected rows, or the clicked one when the context menu is for a row that is not selected; none for a click
    /// below the rows.
    private var actionIDs: Set<UUID> {
        let clicked = outlineView.clickedRow
        guard clicked >= 0, let item = outlineView.item(atRow: clicked) as? HostBrowserItem else { return [] }
        return outlineView.isRowSelected(clicked) ? selectedIDs : [item.id]
    }

    private func changeProgrammatically(_ body: () -> Void) {
        programmaticChanges += 1
        defer { programmaticChanges -= 1 }
        body()
    }

    // MARK: - Following the rows

    func update(rows newRows: [HostBrowserRow], collapsed newCollapsed: Set<UUID>?, selection: Set<UUID>) {
        let rowsChanged = rows != newRows
        let expansionChanged = collapsed != newCollapsed
        collapsed = newCollapsed
        changeProgrammatically {
            if rows == nil {
                root.children = newRows.map(HostBrowserItem.init(row:))
                outlineView.reloadData()
            } else if rowsChanged {
                outlineView.beginUpdates()
                update(root, to: newRows)
                outlineView.endUpdates()
                // Closed folders change no rows on screen; they load again when opened.
                for folder in pendingReloads where outlineView.row(forItem: folder) >= 0 {
                    outlineView.reloadItem(folder, reloadChildren: true)
                }
                pendingReloads = []
            }
            rows = newRows
            if rowsChanged { reindex() }
            if rowsChanged || expansionChanged { restoreExpansion(under: root) }
            if selection != selectedIDs { select(selection) }
        }
    }

    private func reindex() {
        items.removeAll(keepingCapacity: true)
        func walk(_ item: HostBrowserItem) {
            for child in item.children {
                items[child.id] = child
                walk(child)
            }
        }
        walk(root)
    }

    /// Brings one folder's rows in line with `target`: removals first, then moves and insertions in order. Rows shown
    /// open recurse; inside a closed folder nothing is on screen, so its rows are simply replaced.
    private func update(_ folder: HostBrowserItem, to target: [HostBrowserRow]) {
        let parent = outlineItem(folder)
        let isShown = folder === root || (outlineView.row(forItem: folder) >= 0 && outlineView.isItemExpanded(folder))
        guard isShown else {
            let existing = Dictionary(folder.children.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            folder.children = target.map { row in
                guard let item = existing[row.id] else { return HostBrowserItem(row: row) }
                item.row = row
                replaceQuietly(item, with: row.children)
                return item
            }
            if folder !== root, outlineView.row(forItem: folder) >= 0 { pendingReloads.append(folder) }
            return
        }

        let targetIDs = Set(target.map(\.id))
        let removed = IndexSet(folder.children.indices.filter { !targetIDs.contains(folder.children[$0].id) })
        if !removed.isEmpty {
            folder.children = folder.children.indices.filter { !removed.contains($0) }.map { folder.children[$0] }
            outlineView.removeItems(at: removed, inParent: parent, withAnimation: animation(for: removed.count))
        }

        var pending = Set(folder.children.map(\.id))
        let insertAnimation = animation(for: target.count - folder.children.count)
        for (index, row) in target.enumerated() {
            if index < folder.children.count, folder.children[index].id == row.id {
                pending.remove(row.id)
                continue
            }
            if pending.remove(row.id) != nil,
               let from = folder.children[(index + 1)...].firstIndex(where: { $0.id == row.id }) {
                folder.children.insert(folder.children.remove(at: from), at: index)
                outlineView.moveItem(at: from, inParent: parent, to: index, inParent: parent)
            } else {
                folder.children.insert(HostBrowserItem(row: row), at: index)
                outlineView.insertItems(at: IndexSet(integer: index), inParent: parent, withAnimation: insertAnimation)
            }
        }

        for (item, row) in zip(folder.children, target) {
            let contentChanged = item.row.content != row.content
            item.row = row
            if contentChanged { refreshCell(item) }
            if item.isFolder { update(item, to: row.children) }
        }
    }

    /// Replaces the rows under an item nothing shows, keeping the items that stay.
    private func replaceQuietly(_ item: HostBrowserItem, with target: [HostBrowserRow]) {
        let existing = Dictionary(item.children.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        item.children = target.map { row in
            guard let child = existing[row.id] else { return HostBrowserItem(row: row) }
            child.row = row
            replaceQuietly(child, with: row.children)
            return child
        }
    }

    private func animation(for count: Int) -> NSTableView.AnimationOptions {
        count <= 50 ? .effectFade : []
    }

    private func refreshCell(_ item: HostBrowserItem) {
        let row = outlineView.row(forItem: item)
        guard row >= 0, let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? HostCellView
        else { return }
        configure(cell, for: item)
    }

    func configure(_ cell: HostCellView, for item: HostBrowserItem) {
        cell.configure(item.row, isEditing: renaming?.item === item, isWindowActive: outlineView.isWindowActive)
    }

    /// The window became key or stopped being key: the rows dim or brighten.
    func windowActivityDidChange() {
        outlineView.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? HostCellView,
                  let item = outlineView.item(atRow: row) as? HostBrowserItem else { return }
            configure(cell, for: item)
        }
    }

    // MARK: - Expansion

    private func shouldExpand(_ item: HostBrowserItem) -> Bool {
        collapsed.map { !$0.contains(item.id) } ?? true
    }

    /// Opens and closes the shown folders below `item` to match the saved state, top down.
    private func restoreExpansion(under item: HostBrowserItem) {
        for child in item.children where child.isFolder {
            let isExpanded = outlineView.isItemExpanded(child)
            if shouldExpand(child) {
                if !isExpanded { outlineView.expandItem(child) }
                restoreExpansion(under: child)
            } else if isExpanded {
                outlineView.collapseItem(child)
            }
        }
    }

    private func descendantFolderIDs(of item: HostBrowserItem) -> [UUID] {
        item.children.filter(\.isFolder).flatMap { [$0.id] + descendantFolderIDs(of: $0) }
    }

    private func setCollapsed(_ change: (inout Set<UUID>) -> Void) {
        guard var current = collapsed, let onCollapsedChange else { return }
        change(&current)
        guard current != collapsed else { return }
        collapsed = current
        onCollapsedChange(current)
    }

    /// Opens or closes a folder, as a double click or ↩ does.
    private func toggle(_ item: HostBrowserItem) {
        if outlineView.isItemExpanded(item) {
            outlineView.collapseItem(item)
        } else {
            outlineView.expandItem(item)
        }
    }

    // MARK: - Selection

    private func select(_ ids: Set<UUID>) {
        let rows = IndexSet(ids.compactMap { items[$0] }.map { outlineView.row(forItem: $0) }.filter { $0 >= 0 })
        guard rows != outlineView.selectedRowIndexes else { return }
        changeProgrammatically {
            outlineView.selectRowIndexes(rows, byExtendingSelection: false)
        }
        if let first = rows.first { outlineView.scrollRowToVisible(first) }
    }

    // MARK: - Opening

    /// Connects the hosts; folders open or close instead.
    func open(_ items: [HostBrowserItem]) {
        let hosts = items.filter { !$0.isFolder }.map(\.id)
        if !hosts.isEmpty { actions.connect(hosts) }
        if hosts.isEmpty, items.count == 1, let folder = items.first { toggle(folder) }
    }

    func openSelection() {
        open(selectedItems)
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let item = outlineView.item(atRow: row) as? HostBrowserItem else { return }
        open([item])
    }

    /// ← on a closed folder or a host selects the folder it is in, as in Finder.
    func selectParentIfCollapsed() -> Bool {
        guard outlineView.selectedRowIndexes.count == 1, let item = selectedItems.first,
              !(item.isFolder && outlineView.isItemExpanded(item)),
              let parent = outlineView.parent(forItem: item) else { return false }
        let row = outlineView.row(forItem: parent)
        guard row >= 0 else { return false }
        outlineView.selectRowIndexes([row], byExtendingSelection: false)
        outlineView.scrollRowToVisible(row)
        return true
    }

    // MARK: - Focus

    /// Puts the keyboard in the list once it is in a key window (after a tab switch that had it in the sidebar).
    func takeKeyboardFocusWhenShown(_ done: @escaping () -> Void) {
        pendingFocus = done
        if outlineView.window != nil { windowDidChange() }
    }

    func windowDidChange() {
        guard let done = pendingFocus, let window = outlineView.window else { return }
        pendingFocus = nil
        DispatchQueue.main.async { [weak self] in
            if let self, window === NSApp.keyWindow { window.makeFirstResponder(self.outlineView) }
            done()
        }
    }
}

// MARK: - NSOutlineViewDataSource

extension HostBrowserController: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        self.item(item).children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        self.item(item).children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        self.item(item).isFolder
    }
}

// MARK: - NSOutlineViewDelegate

extension HostBrowserController: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let cell = outlineView.makeView(withIdentifier: HostCellView.identifier, owner: self) as? HostCellView
            ?? HostCellView()
        configure(cell, for: self.item(item))
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        self.item(item).row.title
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? HostBrowserItem else { return }
        if programmaticChanges == 0 { setCollapsed { $0.remove(item.id) } }
        // The folders inside open as they were left.
        changeProgrammatically { restoreExpansion(under: item) }
    }

    func outlineViewItemWillCollapse(_ notification: Notification) {
        guard collapsing == nil, let item = notification.userInfo?["NSObject"] as? HostBrowserItem else { return }
        // ⌥ closes the folders inside too, and so does the Behaviour setting.
        let option = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        collapsing = (item, option || collapsesSubfolders)
    }

    /// Also sent first for each open folder inside the one closing, when they close with it.
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? HostBrowserItem else { return }
        let collapsing = self.collapsing
        let isTopmost = collapsing == nil || collapsing?.item === item
        if isTopmost { self.collapsing = nil }
        guard programmaticChanges == 0, isTopmost else { return }
        let inside = collapsing?.withChildren == true ? descendantFolderIDs(of: item) : []
        setCollapsed { $0.insert(item.id); $0.formUnion(inside) }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard programmaticChanges == 0 else { return }
        onSelectionChange(selectedIDs)
    }
}

// MARK: - Context menu

extension HostBrowserController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        for item in actions.menu(actionIDs) { menu.addItem(item) }
    }
}

// MARK: - Inline rename

extension HostBrowserController: NSTextFieldDelegate {
    func renameSelection() {
        guard outlineView.selectedRowIndexes.count == 1, let item = selectedItems.first else { return }
        beginRename(item)
    }

    /// Starts editing the name in place, all of it selected.
    func beginRename(_ item: HostBrowserItem) {
        guard renaming == nil, !isDragging, let window = outlineView.window else { return }
        let row = outlineView.row(forItem: item)
        guard row >= 0 else { return }
        outlineView.scrollRowToVisible(row)
        guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? HostCellView,
              let field = cell.textField else { return }
        renaming = (item, field)
        // A host with no name of its own shows its address; that is what there is to edit from.
        let name = item.row.editableName.isEmpty ? item.row.title : item.row.editableName
        cell.beginEditing(name: name)
        field.delegate = self
        guard window.makeFirstResponder(field) else {
            endRename()
            return
        }
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (name as NSString).length)
    }

    private func endRename() {
        guard let (item, field) = renaming else { return }
        renaming = nil
        field.delegate = nil
        let row = outlineView.row(forItem: item)
        if row >= 0, let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? HostCellView {
            cell.endEditing()
            configure(cell, for: item)
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let (item, field) = renaming, notification.object as? NSTextField === field else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        endRename()
        if movement == NSTextMovement.return.rawValue || movement == NSTextMovement.tab.rawValue {
            outlineView.window?.makeFirstResponder(outlineView)
        }
        let unchanged = name == item.row.editableName || (item.row.editableName.isEmpty && name == item.row.title)
        // A folder needs a name; a host without one shows its address.
        guard !unchanged, !(item.isFolder && name.isEmpty) else { return }
        actions.rename(item.id, name)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)), let (_, field) = renaming, control === field
        else { return false }
        endRename()
        field.abortEditing()
        outlineView.window?.makeFirstResponder(outlineView)
        return true
    }
}

// MARK: - Drag and drop (Custom Order)

extension HostBrowserController {
    @objc func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard allowsReordering, renaming == nil, let item = item as? HostBrowserItem else { return nil }
        let writer = NSPasteboardItem()
        writer.setString(item.id.uuidString, forType: Self.pasteboardType)
        return writer
    }

    @objc func outlineView(
        _ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
        forItems draggedItems: [Any]
    ) {
        draggedIDs = draggedItems.compactMap { ($0 as? HostBrowserItem)?.id }
        // The click that began the drag may have started the slow-click rename's wait; a drag is not a rename.
        self.outlineView.didBeginDrag = true
        self.outlineView.cancelPendingRename()
    }

    @objc func outlineView(
        _ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        draggedIDs = []
    }

    var isDragging: Bool { !draggedIDs.isEmpty }

    @objc func outlineView(
        _ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard let (parent, childIndex) = dropTarget(info) else { return [] }
        outlineView.setDropItem(outlineItem(parent), dropChildIndex: childIndex)
        return .move
    }

    /// Called with the place ``outlineView(_:validateDrop:proposedItem:proposedChildIndex:)`` chose.
    @objc func outlineView(
        _ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int
    ) -> Bool {
        guard allowsReordering, !draggedIDs.isEmpty else { return false }
        let parent = self.item(item)
        let drop: HostBrowserDrop
        if index == NSOutlineViewDropOnItemIndex {
            drop = .inside(parent.id)
        } else if index < parent.children.count {
            drop = .above(parent.children[index].id)
        } else if let last = parent.children.last {
            drop = .below(last.id)
        } else {
            drop = parent === root ? .topLevelEnd : .inside(parent.id)
        }
        actions.drop(draggedIDs, drop)
        return true
    }

    /// Where a drop goes, as a folder and an index in it, or the folder itself (`NSOutlineViewDropOnItemIndex`).
    ///
    /// Worked out from the row under the pointer rather than taken from the outline view, which reads the gap below
    /// a folder as inside it. A folder's row keeps a quarter at each edge for beside it and takes the middle for
    /// inside; a host's row is split in half (``DropPosition``). Below a folder is always after it, open or not. The
    /// empty space below the rows is the end of the top level. Nil where the rows can't go: into themselves.
    private func dropTarget(_ info: any NSDraggingInfo) -> (HostBrowserItem, Int)? {
        guard allowsReordering, (info.draggingSource as? NSOutlineView) === outlineView, !draggedIDs.isEmpty else {
            return nil
        }
        let point = outlineView.convert(info.draggingLocation, from: nil)
        let rowIndex = outlineView.row(at: point)
        guard rowIndex >= 0, let target = outlineView.item(atRow: rowIndex) as? HostBrowserItem else {
            return (root, root.children.count)
        }
        let rect = outlineView.rect(ofRow: rowIndex)
        let position = DropPosition(y: point.y - rect.minY, height: rect.height, isFolder: target.isFolder)
        let parent = (outlineView.parent(forItem: target) as? HostBrowserItem) ?? root
        let index = parent.children.firstIndex { $0 === target } ?? parent.children.count
        let destination: (HostBrowserItem, Int) = switch position {
        case .inside: (target, NSOutlineViewDropOnItemIndex)
        case .above: (parent, index)
        case .below: (parent, index + 1)
        }
        // Not into a dragged folder, or a folder inside one.
        let dragged = Set(draggedIDs)
        var ancestor: HostBrowserItem? = destination.0 === root ? nil : destination.0
        while let current = ancestor {
            if dragged.contains(current.id) { return nil }
            ancestor = outlineView.parent(forItem: current) as? HostBrowserItem
        }
        return destination
    }
}
