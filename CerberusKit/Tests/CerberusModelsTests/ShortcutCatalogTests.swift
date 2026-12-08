import Testing
import Foundation
@testable import CerberusModels

@Suite("Shortcut catalogue")
struct ShortcutCatalogTests {
    @Test("No two shortcuts share the same keys")
    func unique() {
        let keys = ShortcutCatalog.all.map(\.keys)
        #expect(Set(keys).count == keys.count, "\(keys.filter { k in keys.filter { $0 == k }.count > 1 })")
    }

    @Test("The one pair of shortcuts that share keys is Edit and Rename, which act on hosts and on a folder")
    func sharedKeysAreDeliberate() {
        let sharing = AppShortcut.allCases.filter { $0.sharesKeysWith != nil }
        #expect(sharing == [.sidebarRename])
        #expect(AppShortcut.sidebarRename.display == AppShortcut.sidebarEdit.display)
        #expect(AppShortcut.sidebarRename.scope == AppShortcut.sidebarEdit.scope)
    }

    @Test("Every entry says what it does, and every section has entries")
    func complete() {
        #expect(ShortcutCatalog.all.allSatisfy { !$0.keys.isEmpty && !$0.title.isEmpty })
        #expect(ShortcutCatalog.sections.allSatisfy { !$0.shortcuts.isEmpty })
    }

    @Test("Every shortcut the app defines is listed in Help")
    func everyShortcutIsListed() {
        #expect(ShortcutCatalog.unlisted.isEmpty, "\(ShortcutCatalog.unlisted)")
    }

    @Test("Within one place, no two shortcuts share a chord")
    func noChordTwiceInAPlace() {
        for scope in [AppShortcut.Scope.menuBar, .sidebar, .fileTab] {
            let chords = AppShortcut.allCases.filter { $0.scope == scope && $0.sharesKeysWith == nil }.map { $0.display }
            #expect(Set(chords).count == chords.count, "\(scope): \(chords)")
        }
    }

    @Test("A shortcut is written the way Help writes it")
    func display() {
        #expect(AppShortcut.splitDown.display == "⇧⌘D")
        #expect(AppShortcut.sessionRecordings.display == "⌥⇧⌘L")
        #expect(AppShortcut.copyToRightPane.display == "⌃⌘→")
        #expect(AppShortcut.smallerText.display == "⌘−")
        #expect(AppShortcut.sidebarDelete.displayWithScope == "⌘⌫ in the sidebar")
    }

    @Test("The shortcuts people rely on are listed")
    func essentials() {
        let keys = Set(ShortcutCatalog.all.map(\.keys))
        for key in ["⌘K", "⌘T", "⌘W", "⌘D", "⇧⌘D", "⌘F", "⌘R", "⇧⌘B", "⌘,"] { #expect(keys.contains(key), "missing \(key)") }
    }

    @Test("Searching matches keys, titles and menus, and every word must match")
    func search() {
        #expect(ShortcutCatalog.filtered("").count == ShortcutCatalog.sections.count)
        let split = ShortcutCatalog.filtered("split").flatMap(\.shortcuts).map(\.keys)
        #expect(split.contains("⌘D") && split.contains("⇧⌘D"))
        #expect(ShortcutCatalog.filtered("⇧⌘D").flatMap(\.shortcuts).first?.title.contains("downwards") == true)
        #expect(ShortcutCatalog.filtered("debug").flatMap(\.shortcuts).count == 1)
        #expect(ShortcutCatalog.filtered("split replay").isEmpty)
        #expect(ShortcutCatalog.filtered("double-click").flatMap(\.shortcuts).count >= 4)
        #expect(ShortcutCatalog.filtered("zzzz").isEmpty)
    }
}
