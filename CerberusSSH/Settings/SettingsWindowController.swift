import AppKit
import CerberusModels
import Observation
import SwiftData
import SwiftUI

/// The categories shown in the Settings window, in order, for the Back and Forward buttons.
///
/// It follows `AppModel.settingsTab` rather than driving it: whatever chooses a category (the sidebar, a menu item, a
/// quick action) is recorded as a visit, and going back or forward only moves within what was recorded.
struct SettingsHistory: Equatable {
    private(set) var entries: [SettingsTab]
    private(set) var index = 0

    init(start: SettingsTab) { entries = [start] }

    var current: SettingsTab { entries[index] }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index < entries.count - 1 }

    /// Records a category being shown. Showing the one that is already current is not a visit, which is also how
    /// going back or forward is told apart from a new choice.
    mutating func show(_ tab: SettingsTab) {
        guard tab != current else { return }
        entries.removeSubrange((index + 1)...)
        entries.append(tab)
        index += 1
    }

    mutating func back() -> SettingsTab? {
        guard canGoBack else { return nil }
        index -= 1
        return current
    }

    mutating func forward() -> SettingsTab? {
        guard canGoForward else { return nil }
        index += 1
        return current
    }
}

/// Asks the Settings sidebar to take the keyboard, each time the window is opened (as System Settings does). Left to
/// itself the window gave it to the first control of the pane, which for About is a link, shown with a focus ring.
@MainActor
@Observable
final class SettingsSidebarFocus {
    var requests = 0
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
        controller.history = SettingsHistory(start: controller.app.settingsTab)
        controller.window?.toolbar?.validateVisibleItems()
    }

    private init(app: AppModel, container: ModelContainer) {
        self.app = app
        history = SettingsHistory(start: app.settingsTab)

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

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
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
        let toolbar = NSToolbar(identifier: "settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.center()
        window.setFrameAutosaveName("Settings")

        observation = Task { [weak self, app] in
            for await tab in Observations({ app.settingsTab }) {
                self?.shown(tab)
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

    private func shown(_ tab: SettingsTab) {
        history.show(tab)
        window?.title = tab.title
        window?.toolbar?.validateVisibleItems()
    }

    @objc private func goBack(_ sender: Any?) {
        guard let tab = history.back() else { return }
        app.settingsTab = tab
        shown(tab)
    }

    @objc private func goForward(_ sender: Any?) {
        guard let tab = history.forward() else { return }
        app.settingsTab = tab
        shown(tab)
    }

    // MARK: NSWindowDelegate

    /// Each opening starts a fresh history, as in System Settings.
    func windowWillClose(_ notification: Notification) {
        history = SettingsHistory(start: app.settingsTab)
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
        if let tab { settingsTab = tab }
        SettingsWindowController.show(app: self)
    }
}
