import AppKit
import CerberusModels
import Observation
import SwiftData
import SwiftUI

/// Where the Settings window has been, in order, for the Back and Forward buttons: each category shown, and each
/// setting jumped to from search.
///
/// It follows `AppModel.settingsLocation` rather than driving it: whatever chooses a category or a setting (the sidebar,
/// a search result, a menu item, a quick action) is recorded as a visit, and going back or forward only moves within
/// what was recorded.
struct SettingsHistory: Equatable {
    private(set) var entries: [SettingsLocation]
    private(set) var index = 0

    init(start: SettingsLocation) { entries = [start] }

    var current: SettingsLocation { entries[index] }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index < entries.count - 1 }

    /// Records a place being shown. Showing the one that is already current is not a visit, which is also how going
    /// back or forward is told apart from a new choice.
    mutating func show(_ location: SettingsLocation) {
        guard location != current else { return }
        entries.removeSubrange((index + 1)...)
        entries.append(location)
        index += 1
    }

    mutating func back() -> SettingsLocation? {
        guard canGoBack else { return nil }
        index -= 1
        return current
    }

    mutating func forward() -> SettingsLocation? {
        guard canGoForward else { return nil }
        index += 1
        return current
    }
}

/// Asks the Settings sidebar to take the keyboard: its list each time the window is opened (as System Settings does;
/// left to itself the window gave it to the first control of the pane, which for About is a link, shown with a focus
/// ring), and its search field for ⌘F.
@MainActor
@Observable
final class SettingsSidebarFocus {
    var requests = 0
    var searchRequests = 0
}

/// The Settings window. ⌘F goes to the search field here, not to Find in the terminal: the window is offered key
/// equivalents before the menu bar is, and a sheet in front of it is a window of its own, so its fields keep ⌘F.
private final class SettingsWindow: NSWindow {
    var onFind: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, AppShortcut.find.matches(event), let onFind {
            onFind()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The Settings split view. The sidebar has a fixed width and can never be collapsed: by dragging its edge, by
/// resizing the window, or by Toggle Sidebar.
private final class SettingsSplitViewController: NSSplitViewController {
    override func toggleSidebar(_ sender: Any?) {}

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleSidebar(_:)) { return false }
        return super.validateUserInterfaceItem(item)
    }

    /// No part of the divider can be dragged, so the pointer never turns into a resize cursor over it.
    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        .zero
    }
}

private extension NSToolbarItem.Identifier {
    static let settingsBack = Self("settings-back")
    static let settingsForward = Self("settings-forward")
}

/// The Settings window (⌘,). AppKit owns the window and its split view, so the sidebar is the real full-height one and
/// nothing can turn collapsing back on; the category list and the panes are SwiftUI, hosted inside it. The chosen
/// category is `AppModel.settingsTab`, so setting it before opening the window lands on that category.
///
/// There is one, made the first time Settings opens and kept (hidden, not released) when it is closed.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation {
    private static var shared: SettingsWindowController?

    static let sidebarWidth: CGFloat = 160
    static let size = NSSize(width: 880, height: 600)
    static let windowIdentifier = NSUserInterfaceItemIdentifier("settings-window")

    private let app: AppModel
    private let focus = SettingsSidebarFocus()
    private var history: SettingsHistory
    private var observation: Task<Void, Never>?

    /// Opens the window, or brings it to the front, on whatever category `app.settingsTab` names.
    static func show(app: AppModel) {
        guard let container = app.context?.container else {
            CerberusLog.error("settings", "Settings was asked for before the store was open")
            return
        }
        let controller = shared ?? SettingsWindowController(app: app, container: container)
        shared = controller
        controller.present()
    }

    /// Starts the Back and Forward history again from the category showing (a UI test's reset).
    static func resetHistory() {
        guard let controller = shared else { return }
        controller.history = SettingsHistory(start: controller.app.settingsLocation)
        controller.window?.toolbar?.validateVisibleItems()
    }

    private init(app: AppModel, container: ModelContainer) {
        self.app = app
        history = SettingsHistory(start: app.settingsLocation)

        let sidebar = NSHostingController(rootView: SettingsSidebar(focus: focus).environment(app).modelContainer(container))
        let detail = NSHostingController(rootView: SettingsDetail().environment(app).modelContainer(container))
        // The split view and the window set the sizes, not the SwiftUI content.
        sidebar.sizingOptions = []
        detail.sizingOptions = []

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.canCollapse = false
        sidebarItem.canCollapseFromWindowResize = false
        sidebarItem.minimumThickness = Self.sidebarWidth
        sidebarItem.maximumThickness = Self.sidebarWidth

        let split = SettingsSplitViewController()
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(NSSplitViewItem(viewController: detail))

        let window = SettingsWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = split
        window.setContentSize(Self.size)
        window.contentMinSize = Self.size
        window.identifier = Self.windowIdentifier
        window.title = app.settingsTab.title
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isExcludedFromWindowsMenu = true
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenNone)
        super.init(window: window)

        window.delegate = self
        window.onFind = { [focus] in focus.searchRequests += 1 }
        let toolbar = NSToolbar(identifier: "settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.center()
        window.setFrameAutosaveName("Settings")

        observation = Task { [weak self, app] in
            for await location in Observations({ app.settingsLocation }) {
                self?.shown(location)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not made from a nib") }

    private func present() {
        let wasVisible = window?.isVisible == true
        window?.makeKeyAndOrderFront(nil)
        if !wasVisible { focus.requests += 1 }
    }

    private func shown(_ location: SettingsLocation) {
        history.show(location)
        window?.title = location.tab.title
        window?.toolbar?.validateVisibleItems()
    }

    @objc private func goBack(_ sender: Any?) {
        guard let location = history.back() else { return }
        app.showSettings(location)
        shown(location)
    }

    @objc private func goForward(_ sender: Any?) {
        guard let location = history.forward() else { return }
        app.showSettings(location)
        shown(location)
    }

    // MARK: NSWindowDelegate

    /// Each opening starts a fresh history, as in System Settings.
    func windowWillClose(_ notification: Notification) {
        history = SettingsHistory(start: app.settingsLocation)
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, .settingsBack, .settingsForward]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let isBack = identifier == .settingsBack
        guard isBack || identifier == .settingsForward else { return nil }
        let title = isBack ? "Back" : "Forward"
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = title
        item.toolTip = title
        item.image = NSImage(systemSymbolName: isBack ? "chevron.backward" : "chevron.forward", accessibilityDescription: title)
        item.isNavigational = true
        item.isBordered = true
        item.target = self
        item.action = isBack ? #selector(goBack(_:)) : #selector(goForward(_:))
        return item
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case .settingsBack: history.canGoBack
        case .settingsForward: history.canGoForward
        default: true
        }
    }
}

extension AppModel {
    /// Opens the Settings window (⌘,), on `tab` when one is given.
    func openSettings(_ tab: SettingsTab? = nil) {
        if let tab { chooseSettingsTab(tab) }
        SettingsWindowController.show(app: self)
    }

    /// Shows a category from its top, leaving behind any setting jumped to before.
    func chooseSettingsTab(_ tab: SettingsTab) {
        settingsJump = nil
        settingsTab = tab
    }

    /// Shows the category a setting is in, scrolled to that setting, which is highlighted briefly.
    func jumpToSetting(_ anchor: SettingsAnchor) {
        settingsTab = anchor.tab
        settingsJump = SettingsJump(anchor: anchor, serial: (settingsJump?.serial ?? 0) + 1)
    }

    /// Where Settings is: the category showing, and the setting jumped to in it, if any.
    var settingsLocation: SettingsLocation {
        let anchor = settingsJump.flatMap { $0.anchor.tab == settingsTab ? $0.anchor : nil }
        return SettingsLocation(tab: settingsTab, anchor: anchor)
    }

    /// Goes back to a place Settings has been (Back and Forward).
    func showSettings(_ location: SettingsLocation) {
        if let anchor = location.anchor { jumpToSetting(anchor) } else { chooseSettingsTab(location.tab) }
    }
}
