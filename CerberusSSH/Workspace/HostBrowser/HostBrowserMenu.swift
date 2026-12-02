import AppKit
import CerberusModels

/// A menu item that runs a closure. Not main-actor isolated as a class, since it inherits `NSMenuItem`'s nonisolated
/// initializers; everything it does happens on the main thread, where menus run.
nonisolated final class ActionMenuItem: NSMenuItem {
    private var handler: (@MainActor () -> Void)?

    @MainActor convenience init(
        _ title: String, symbol: String? = nil, shortcut: AppShortcut? = nil, isEnabled: Bool = true,
        handler: @escaping @MainActor () -> Void
    ) {
        self.init(title: title, action: #selector(run(_:)), keyEquivalent: "")
        self.handler = handler
        target = self
        self.isEnabled = isEnabled
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        if let shortcut { show(shortcut) }
    }

    @objc private func run(_ sender: Any?) {
        guard let handler else { return }
        MainActor.assumeIsolated { handler() }
    }
}

extension NSMenuItem {
    /// A submenu item with a title and an optional symbol.
    static func submenu(_ title: String, symbol: String? = nil, items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        for child in items { menu.addItem(child) }
        item.submenu = menu
        return item
    }

    /// Shows the key of one of the app's shortcuts beside the item. A context menu only shows it: the key itself is
    /// handled by ``SidebarKeyHandler`` and the menu bar.
    func show(_ shortcut: AppShortcut) {
        switch shortcut.key {
        case .character(let c): keyEquivalent = String(c).lowercased()
        case .left: keyEquivalent = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        case .right: keyEquivalent = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        case .up: keyEquivalent = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        case .down: keyEquivalent = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        case .delete: keyEquivalent = String(Character(UnicodeScalar(NSBackspaceCharacter)!))
        }
        var flags: NSEvent.ModifierFlags = []
        if shortcut.modifiers.contains(.command) { flags.insert(.command) }
        if shortcut.modifiers.contains(.shift) { flags.insert(.shift) }
        if shortcut.modifiers.contains(.option) { flags.insert(.option) }
        if shortcut.modifiers.contains(.control) { flags.insert(.control) }
        keyEquivalentModifierMask = flags
    }
}

/// "Move To…" as an AppKit menu: the top level, then the folders as submenus that follow the tree. A folder with
/// subfolders opens a submenu of its own, whose first item moves into that folder itself.
@MainActor
enum MoveToMenuItems {
    static func item(folders: [TreeNode], moving: [TreeNode], onMove: @escaping @MainActor (TreeNode?) -> Void) -> NSMenuItem {
        let roots = folders.filter { $0.parent == nil }
        var items: [NSMenuItem] = [ActionMenuItem("None (Top Level)") { onMove(nil) }]
        if !roots.isEmpty { items.append(.separator()) }
        items += children(roots, moving: moving, onMove: onMove)
        return .submenu("Move To…", symbol: "folder", items: items)
    }

    private static func children(
        _ nodes: [TreeNode], moving: [TreeNode], onMove: @escaping @MainActor (TreeNode?) -> Void
    ) -> [NSMenuItem] {
        nodes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { folder in
            let subfolders = (folder.children ?? []).filter(\.isFolder)
            let allowed = moving.allSatisfy { $0.canMove(under: folder) }
            if subfolders.isEmpty {
                return ActionMenuItem(folder.name, isEnabled: allowed) { onMove(folder) }
            }
            return .submenu(folder.name, items:
                [ActionMenuItem("This Folder", isEnabled: allowed) { onMove(folder) }, .separator()]
                + children(subfolders, moving: moving, onMove: onMove)
            )
        }
    }
}
