import Foundation

/// Every keyboard shortcut the app defines, for the Help window. The menus set
/// their own key equivalents in code, so this list is kept by hand: **when a shortcut is added
/// or changed, change it here too.** A test checks that no two entries share a key.
public enum ShortcutCatalog {
    public struct Shortcut: Equatable, Sendable, Identifiable {
        public var keys: String
        public var title: String
        /// Where it is in the menu bar, when it is, so it can be found without the key.
        public var menu: String?
        /// The shortcuts this entry describes (empty for a key the system owns, or a mouse action).
        public var covers: [AppShortcut] = []
        public var id: String { keys + title }

        public init(_ keys: String, _ title: String, menu: String? = nil) {
            self.keys = keys; self.title = title; self.menu = menu
        }

        /// An entry for a shortcut the app defines: its keys come from ``AppShortcut``, so they cannot drift from
        /// the menu. `also` are others written in the same entry; `keys` overrides how the entry's keys read.
        public init(_ shortcut: AppShortcut, _ title: String, menu: String? = nil, keys: String? = nil, also: [AppShortcut] = []) {
            self.keys = keys ?? shortcut.displayWithScope
            self.title = title
            self.menu = menu
            self.covers = [shortcut] + also
        }
    }

    public struct Section: Equatable, Sendable, Identifiable {
        public var title: String
        public var systemImage: String
        public var shortcuts: [Shortcut]
        public var id: String { title }
    }

    public static let sections: [Section] = [
        Section(title: "General", systemImage: "command", shortcuts: [
            .init(.quickConnect, "Quick connect: go to the search field in the toolbar, type to find a host (↩ new tab, ⌥↩ split, ⇧↩ window)", menu: "File"),
            .init(.newHost, "New host, in the selected folder if one is selected", menu: "File"),
            .init(.newFolder, "New folder, inside the selected folder if one is selected (in a file pane: a folder there)", menu: "File"),
            .init(.newTab, "New tab", menu: "File"),
            .init("⌘,", "Settings", menu: "CerberusSSH"),
            .init(.help, "Help", menu: "Help"),
            .init(.inspector, "Show or hide the host inspector", menu: "View"),
            .init(.exportBackup, "Export a vault backup", menu: "Vault"),
        ]),
        Section(title: "Tabs and panes", systemImage: "rectangle.split.2x1", shortcuts: [
            .init("⌘1 … ⌘8", "Switch to tab 1 to 8 in this window", menu: "Tab"),
            .init("⌘9", "Switch to the last tab", menu: "Tab"),
            .init(.splitRight, "Split the pane to the right", menu: "Session"),
            .init(.splitDown, "Split the pane downwards", menu: "Session"),
            .init(.selectPaneLeft, "Select the pane on that side of this one", menu: "Session", keys: "⌥⌘← → ↑ ↓",
                  also: [.selectPaneRight, .selectPaneAbove, .selectPaneBelow]),
            .init(.nextPane, "Move to the next pane", menu: "Session"),
            .init(.previousPane, "Move to the previous pane", menu: "Session"),
            .init(.movePaneToTab, "Move the focused pane into a tab of its own", menu: "Session"),
            .init(.browseFiles, "Open SFTP for the host of the focused terminal", menu: "File"),
            .init(.closePane, "Close the pane (and the tab, when it was the last one; in a file tab, the tab)", menu: "File"),
        ]),
        Section(title: "In the sidebar (host or folder selected)", systemImage: "sidebar.left", shortcuts: [
            .init(.sidebarConnect, "Connect the selected host(s), each in a new tab", menu: "Host"),
            .init(.sidebarSFTP, "Open SFTP for the selected host (two hosts: copy between them)", menu: "Host"),
            .init(.sidebarEdit, "Edit the selected host(s); with a folder selected, rename it", menu: "Host", also: [.sidebarRename]),
            .init(.sidebarDuplicate, "Duplicate the selected host(s)", menu: "Host"),
            .init(.sidebarDelete, "Delete the selected host or folder (asks first)", menu: "Host"),
        ]),
        Section(title: "In a file tab", systemImage: "folder", shortcuts: [
            .init(.filesCopy, "Copy the selected files (inside the app: to and from Finder, drag and drop)", menu: "Edit"),
            .init(.filesPaste, "Paste into the folder shown in the focused pane (in the folder they came from: as \"… (copy)\")", menu: "Edit"),
            .init(.filesMoveHere, "Move what was copied here instead of copying it (Finder's Move Item Here); the originals go once they have arrived", menu: "Edit"),
            .init(.filesNewFolder, "New folder", menu: "Files"),
            .init(.filesRename, "Rename the selected row", menu: "Files"),
            .init(.filesDelete, "Delete the selected rows (asks first)", menu: "Files"),
            .init(.filesPermissions, "Permissions (Get Info)", menu: "Files"),
            .init(.filesRefresh, "Refresh the folder", menu: "Files"),
            .init(.filesOpen, "Open the selected folder (⌘↑ goes up, Return opens too)", menu: "Files", also: [.goUpFolder]),
            .init(.copyToRightPane, "Copy the selection to the other pane", menu: "Files", keys: "⌃⌘→ ⌃⌘← in a file tab", also: [.copyToLeftPane]),
            .init(.moveToRightPane, "Move the selection to the other pane", menu: "Files", keys: "⌃⌥⌘→ ⌃⌥⌘← in a file tab", also: [.moveToLeftPane]),
            .init("⌥⌘← ⌥⌘→ in a file tab", "Focus the left or right pane (also ⌘[ and ⌘])", menu: "Session"),
        ]),
        Section(title: "Working in a terminal", systemImage: "terminal", shortcuts: [
            .init("⌘C", "Copy the selected text"),
            .init("⌘V", "Paste (multi-line pastes ask first)"),
            .init(.find, "Find in the scrollback (in Settings: search the settings)", menu: "Edit"),
            .init(.findNext, "Find next", menu: "Edit"),
            .init(.findPrevious, "Find previous", menu: "Edit"),
            .init(.biggerText, "Bigger text", menu: "Terminal"),
            .init(.smallerText, "Smaller text", menu: "Terminal"),
            .init(.resetText, "Reset the text size", menu: "Terminal"),
            .init(.snippets, "Insert a snippet", menu: "Session"),
            .init(.broadcast, "Turn broadcast on or off: typing goes to every ticked pane", menu: "Session"),
        ]),
        Section(title: "With the mouse", systemImage: "cursorarrow.click", shortcuts: [
            .init("Double-click a host", "Connect to it (so does Return)"),
            .init("Double-click a folder", "Close or open it; with the setting on (Settings ▸ Behaviour), its subfolders close too"),
            .init("Double-click a forward", "Start it with no terminal, or stop it (sidebar ▸ Port Forwards)"),
            .init("Double-click a tab", "Rename it"),
            .init("Middle-click a tab", "Close it"),
            .init("Right-click a host", "Connect (always in a new tab), SFTP, edit, duplicate or delete it"),
            .init("Right-click a pane", "Copy, paste, find, split on any side, move to a tab, broadcast, the logs, close"),
            .init("Right-click a file", "Copy, paste, copy to the other pane, rename, permissions, delete (keys are shown)"),
            .init("Drag a tab out", "Open it in a window of its own"),
            .init("Drag a tab onto a terminal", "Join it to the side of the middle you let go on"),
        ]),
        Section(title: "Connections and logs", systemImage: "network", shortcuts: [
            .init(.reconnect, "Reconnect a session that has ended"),
            .init(.connectionLog, "Show the connection log", menu: "Debug"),
            .init(.replayLog, "Replay the host's latest recorded session", menu: "Session"),
            .init(.sessionRecordings, "Open the list of recordings", menu: "Session"),
            .init(.portForwards, "Show every port forward, and switch them on or off", menu: "Session"),
            .init("Space", "Play or pause, in the replay window"),
        ]),
    ]

    /// The shortcuts the app defines that Help does not list (there should be none).
    public static var unlisted: [AppShortcut] {
        let listed = Set(all.flatMap(\.covers))
        return AppShortcut.allCases.filter { !listed.contains($0) }
    }

    public static var all: [Shortcut] { sections.flatMap(\.shortcuts) }

    /// The shortcuts matching `text` in their key, title or menu; every section for an empty search.
    public static func filtered(_ text: String) -> [Section] {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return sections }
        return sections.compactMap { section in
            let kept = section.shortcuts.filter { shortcut in
                let hay = (shortcut.keys + " " + shortcut.title + " " + (shortcut.menu ?? "") + " " + section.title).lowercased()
                return words.allSatisfy { hay.contains($0) }
            }
            return kept.isEmpty ? nil : Section(title: section.title, systemImage: section.systemImage, shortcuts: kept)
        }
    }
}
