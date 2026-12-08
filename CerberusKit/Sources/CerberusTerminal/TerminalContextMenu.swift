import AppKit
import SwiftTerm

/// One extra line in a terminal's right-click menu, supplied by whoever hosts the view.
/// The terminal module knows nothing about what these do.
/// A key shown next to a menu item (for the main menu's command that does the same).
public struct MenuShortcut: Sendable {
    public var key: String
    public var modifiers: NSEvent.ModifierFlags
    public init(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) { self.key = key; self.modifiers = modifiers }
}

public struct TerminalMenuEntry {
    public enum Kind { case action, separator, submenu }

    public var kind: Kind
    public var title: String
    public var systemImage: String?
    public var isEnabled: Bool
    public var shortcut: MenuShortcut?
    public var perform: @MainActor () -> Void
    /// The items under a submenu; empty for anything else.
    public var children: [TerminalMenuEntry] = []

    public init(_ title: String, systemImage: String? = nil, shortcut: MenuShortcut? = nil, isEnabled: Bool = true, perform: @escaping @MainActor () -> Void) {
        self.shortcut = shortcut
        self.kind = .action
        self.title = title
        self.systemImage = systemImage
        self.isEnabled = isEnabled
        self.perform = perform
    }

    /// An item that opens a submenu of `children`.
    public static func submenu(_ title: String, systemImage: String? = nil, _ children: [TerminalMenuEntry]) -> TerminalMenuEntry {
        var entry = TerminalMenuEntry(title, systemImage: systemImage, perform: {})
        entry.kind = .submenu
        entry.children = children
        return entry
    }

    public static var separator: TerminalMenuEntry {
        var entry = TerminalMenuEntry("", perform: {})
        entry.kind = .separator
        return entry
    }
}

/// A menu item that runs a closure.
@MainActor
final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, symbol: String?, enabled: Bool, shortcut: MenuShortcut? = nil, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: shortcut?.key ?? "")
        if let shortcut { keyEquivalentModifierMask = shortcut.modifiers }
        target = self
        isEnabled = enabled
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

extension GuardedTerminalView {
    /// The standard terminal items (copy, paste, select all, find), then the host's own.
    @MainActor
    func makeContextMenu(extra: [TerminalMenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let hasSelection = !(getSelection() ?? "").isEmpty
        let hasText = !(NSPasteboard.general.string(forType: .string) ?? "").isEmpty
        let standard: [TerminalMenuEntry] = [
            .init("Copy", systemImage: "doc.on.doc", shortcut: .init("c"), isEnabled: hasSelection) { [weak self] in
                guard let self else { return }
                self.copy(self)
            },
            .init("Paste", systemImage: "doc.on.clipboard", shortcut: .init("v"), isEnabled: hasText) { [weak self] in
                guard let self else { return }
                self.paste(self)
            },
            .init("Select All", systemImage: "selection.pin.in.out", shortcut: .init("a")) { [weak self] in
                guard let self else { return }
                self.selectAll(self)
            },
            .init("Find…", systemImage: "magnifyingglass", shortcut: .init("f")) { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
                let item = NSMenuItem()
                item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
                self.performFindPanelAction(item)
            },
        ]
        Self.fill(menu, with: standard + (extra.isEmpty ? [] : [.separator] + extra))
        return menu
    }

    private static func fill(_ menu: NSMenu, with entries: [TerminalMenuEntry]) {
        menu.autoenablesItems = false
        for entry in entries {
            switch entry.kind {
            case .separator: menu.addItem(.separator())
            case .action:
                menu.addItem(ClosureMenuItem(entry.title, symbol: entry.systemImage, enabled: entry.isEnabled, shortcut: entry.shortcut, handler: entry.perform))
            case .submenu:
                let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
                if let symbol = entry.systemImage { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
                item.isEnabled = entry.isEnabled
                let submenu = NSMenu(title: entry.title)
                fill(submenu, with: entry.children)
                item.submenu = submenu
                menu.addItem(item)
            }
        }
    }
}
