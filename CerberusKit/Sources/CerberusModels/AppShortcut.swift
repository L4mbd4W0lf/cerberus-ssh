import Foundation

/// Every keyboard shortcut the app defines, in one place. The menus, the context menus, the key handlers for the
/// sidebar and the file tab, and the Help window's list all read their keys from here, so a key changed here
/// changes everywhere and a shortcut cannot be forgotten in Help (a test checks that each one is listed).
public struct ShortcutModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = ShortcutModifiers(rawValue: 1)
    public static let shift = ShortcutModifiers(rawValue: 2)
    public static let option = ShortcutModifiers(rawValue: 4)
    public static let control = ShortcutModifiers(rawValue: 8)
}

public enum ShortcutKey: Hashable, Sendable {
    case character(Character)
    case left, right, up, down, delete

    /// How the key is written in Help.
    public var label: String {
        switch self {
        case .character("-"): "−"
        case .character(let c): String(c).uppercased()
        case .left: "←"
        case .right: "→"
        case .up: "↑"
        case .down: "↓"
        case .delete: "⌫"
        }
    }
}

public enum AppShortcut: String, CaseIterable, Sendable {
    // The menu bar (and the toolbar's Reconnect).
    case quickConnect, newHost, newFolder, newTab, help, inspector, exportBackup
    case closePane, browseFiles, splitRight, splitDown, movePaneToTab
    case selectPaneLeft, selectPaneRight, selectPaneAbove, selectPaneBelow, nextPane, previousPane
    case broadcast, snippets, find, findNext, findPrevious
    case biggerText, smallerText, resetText
    case connectionLog, replayLog, sessionRecordings, portForwards, reconnect
    case copyToRightPane, copyToLeftPane, moveToRightPane, moveToLeftPane, goUpFolder
    // With the sidebar's list active.
    case sidebarConnect, sidebarSFTP, sidebarEdit, sidebarDuplicate, sidebarRename, sidebarDelete
    // With a list in a file tab active.
    case filesCopy, filesPaste, filesMoveHere, filesNewFolder, filesRename, filesDelete, filesPermissions, filesRefresh, filesOpen

    public enum Scope: Sendable { case menuBar, sidebar, fileTab }

    public var scope: Scope {
        switch self {
        case .sidebarConnect, .sidebarSFTP, .sidebarEdit, .sidebarDuplicate, .sidebarRename, .sidebarDelete: .sidebar
        case .filesCopy, .filesPaste, .filesMoveHere, .filesNewFolder, .filesRename, .filesDelete, .filesPermissions, .filesRefresh, .filesOpen: .fileTab
        default: .menuBar
        }
    }

    /// The shortcut whose keys this one deliberately shares, which of the two acts depending on what is selected:
    /// ⌘E edits the selected hosts, and renames the selected folder.
    public var sharesKeysWith: AppShortcut? { self == .sidebarRename ? .sidebarEdit : nil }

    public var key: ShortcutKey {
        switch self {
        case .quickConnect: .character("k")
        case .newHost, .newFolder, .filesNewFolder: .character("n")
        case .newTab, .movePaneToTab: .character("t")
        case .help: .character("?")
        case .inspector, .filesPermissions: .character("i")
        case .sidebarRename, .exportBackup, .sidebarEdit: .character("e")
        case .closePane: .character("w")
        case .browseFiles, .sidebarConnect, .sidebarSFTP: .character("s")
        case .splitRight, .splitDown, .sidebarDuplicate: .character("d")
        case .selectPaneLeft, .copyToLeftPane, .moveToLeftPane: .left
        case .selectPaneRight, .copyToRightPane, .moveToRightPane: .right
        case .selectPaneAbove, .goUpFolder: .up
        case .selectPaneBelow, .filesOpen: .down
        case .nextPane: .character("]")
        case .previousPane: .character("[")
        case .broadcast: .character("b")
        case .snippets: .character("k")
        case .find: .character("f")
        case .findNext, .findPrevious: .character("g")
        case .biggerText: .character("+")
        case .smallerText: .character("-")
        case .resetText: .character("0")
        case .connectionLog, .replayLog, .sessionRecordings: .character("l")
        case .portForwards: .character("p")
        case .reconnect, .filesRefresh: .character("r")
        case .filesRename: .character("r")
        case .sidebarDelete, .filesDelete: .delete
        case .filesCopy: .character("c")
        case .filesPaste, .filesMoveHere: .character("v")
        }
    }

    public var modifiers: ShortcutModifiers {
        switch self {
        case .quickConnect, .newHost, .newTab, .help, .closePane, .find, .findNext, .biggerText, .smallerText, .resetText,
             .nextPane, .previousPane, .reconnect, .goUpFolder, .sidebarConnect, .sidebarEdit, .sidebarDelete,
             .filesCopy, .filesPaste, .filesPermissions, .filesDelete, .filesRefresh, .filesOpen, .sidebarRename:
            [.command]
        case .exportBackup, .browseFiles, .splitDown, .broadcast, .snippets, .findPrevious, .connectionLog,
             .sidebarSFTP, .sidebarDuplicate, .newFolder, .filesNewFolder:
            [.command, .shift]
        case .splitRight: [.command]
        case .inspector, .movePaneToTab, .selectPaneLeft, .selectPaneRight, .selectPaneAbove, .selectPaneBelow,
             .replayLog, .portForwards, .filesRename, .filesMoveHere:
            [.command, .option]
        case .sessionRecordings: [.command, .option, .shift]
        case .copyToRightPane, .copyToLeftPane: [.command, .control]
        case .moveToRightPane, .moveToLeftPane: [.command, .control, .option]
        }
    }

    /// The keys as Help writes them: ⌃⌥⇧⌘ and the key.
    public var display: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + key.label
    }

    /// `display` with where it works, when that is not everywhere ("⌘S in the sidebar").
    public var displayWithScope: String {
        switch scope {
        case .menuBar: display
        case .sidebar: display + " in the sidebar"
        case .fileTab: display + " in a file pane"
        }
    }
}
