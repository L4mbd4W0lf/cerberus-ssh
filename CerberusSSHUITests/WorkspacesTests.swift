import XCTest

/// The sidebar's Workspaces tab: saved sets of hosts that open together. The basic seed's hosts are not reachable,
/// so these tests are about where tabs and panes go, not about the connections in them.
final class WorkspacesTests: CerberusUITestCase {
    private func element(_ id: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func row(_ name: String) -> XCUIElement { element("workspace-row-\(name)") }

    /// A tab's button: "web-1, Close tab", or with panes "deploy, 2, Close tab".
    private func tab(_ title: String, panes: Int = 1, in window: XCUIElement? = nil) -> XCUIElement {
        (window ?? mainWindow).buttons[panes > 1 ? "\(title), \(panes), Close tab" : "\(title), Close tab"]
    }

    private var tabCount: Int { mainWindow.buttons.matching(NSPredicate(format: "label ENDSWITH ', Close tab'")).count }

    private func chooseContextItem(_ title: String) {
        let items = app.menuItems.matching(identifier: title)
        wait(items.firstMatch, "no \(title) in the menu")
        (items.allElementsBoundByIndex.first(where: { $0.isHittable }) ?? items.firstMatch).click()
    }

    private func launchWith(_ workspaces: [(name: String, hosts: [String], opening: String)]) {
        options.workspaces = workspaces
        launch()
        showSidebarTab(.workspaces)
    }

    @MainActor func testWithNoWorkspacesTheTabSaysWhatOneIs() {
        launch()
        showSidebarTab(.workspaces)
        wait(mainWindow.staticTexts["No Workspaces"], "no empty state")
    }

    @MainActor func testAWorkspaceIsListedWithItsHostCountAndHowItOpens() {
        launchWith([("deploy", ["web-1", "db-1"], "currentWindowPanes"), ("gone", ["web-1", "no-such-host"], "newWindowTabs")])
        wait(row("deploy"), "the workspace is not listed")
        XCTAssertTrue((row("deploy").label + (row("deploy").value as? String ?? "")).contains("2 hosts · Panes"), row("deploy").debugDescription)
        // A host deleted since is counted as missing.
        let gone = row("gone").label + (row("gone").value as? String ?? "")
        XCTAssertTrue(gone.contains("1 missing") && gone.contains("Tabs, new window"), gone)
    }

    @MainActor func testDoubleClickOpensATabForEachHostInThisWindow() {
        launchWith([("pair", ["web-1", "db-1"], "currentWindowTabs")])
        wait(row("pair"))
        row("pair").doubleClick()
        wait(tab("web-1"), "web-1 did not get a tab")
        wait(tab("db-1"), "db-1 did not get a tab")
        XCTAssertEqual(tabCount, 2)
    }

    @MainActor func testReturnOpensTheSelectedWorkspace() {
        launchWith([("pair", ["web-1", "db-1"], "currentWindowTabs")])
        wait(row("pair"))
        row("pair").click()
        app.typeKey(.return, modifierFlags: [])
        wait(tab("db-1"), "Return did not open the workspace")
        // Once, not twice.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(tabCount, 2)
    }

    @MainActor func testAsPanesItOpensOneTabNamedAfterTheWorkspace() {
        launchWith([("deploy", ["web-1", "web-2", "db-1"], "currentWindowPanes")])
        wait(row("deploy"))
        row("deploy").doubleClick()
        wait(tab("deploy", panes: 3), "no tab of three panes named after the workspace")
        XCTAssertEqual(tabCount, 1)
    }

    @MainActor func testOpenAsOpensAnotherWayThisTimeOnly() {
        launchWith([("pair", ["web-1", "db-1"], "currentWindowTabs")])
        wait(row("pair"))
        row("pair").rightClick()
        wait(app.menuItems["Open As"])
        app.menuItems["Open As"].hover()
        chooseContextItem("Current Window + Panes")
        wait(tab("pair", panes: 2), "Open As ▸ Panes did not open panes")

        // The workspace still opens its own way.
        row("pair").doubleClick()
        wait(tab("web-1"), "a double-click no longer opens tabs")
    }

    @MainActor func testNewWindowOpensTheTabsInAWindowOfTheirOwn() {
        launchWith([("pair", ["web-1", "db-1"], "newWindowTabs")])
        wait(row("pair"))
        let windows = app.windows.count
        row("pair").doubleClick()
        eventually("no new window opened") { self.app.windows.count == windows + 1 }
        // The window with the sidebar has no tabs; the new one, which has no sidebar, has both.
        let closeButtons = NSPredicate(format: "label ENDSWITH ', Close tab'")
        eventually("the tabs are not both in one window") {
            self.app.windows.allElementsBoundByIndex.contains { $0.buttons.matching(closeButtons).count == 2 }
        }
        for window in app.windows.allElementsBoundByIndex {
            let hasSidebar = window.buttons["sidebar-tab-workspaces"].exists
            let tabs = window.buttons.matching(closeButtons).count
            XCTAssertEqual(tabs, hasSidebar ? 0 : 2, "\(hasSidebar ? "the main window" : "the new window") has \(tabs) tabs")
        }
    }

    @MainActor func testADeletedHostIsSkippedAndSaidSo() {
        launchWith([("gone", ["web-1", "no-such-host"], "currentWindowTabs")])
        wait(row("gone"))
        row("gone").doubleClick()
        wait(tab("web-1"), "the host that is there was not opened")
        let message = app.staticTexts.matching(NSPredicate(format: "value CONTAINS '1 host has been deleted' OR label CONTAINS '1 host has been deleted'")).firstMatch
        wait(message, "nothing said a host was skipped")
        XCTAssertEqual(tabCount, 1)
    }

    @MainActor func testRenameDuplicateAndDelete() {
        launchWith([("deploy", ["web-1"], "currentWindowTabs")])
        wait(row("deploy"))

        row("deploy").rightClick()
        chooseContextItem("Duplicate")
        wait(row("deploy copy"), "Duplicate made no copy")

        row("deploy copy").rightClick()
        chooseContextItem("Rename…")
        let field = app.textFields["workspace-rename-field"]
        wait(field, "no field to rename in")
        field.typeKey("a", modifierFlags: .command)
        field.typeText("staging\r")
        wait(row("staging"), "the rename did not take")
        waitGone(row("deploy copy"))

        row("staging").rightClick()
        chooseContextItem("Delete…")
        let confirm = app.buttons["workspace-delete-confirm"]
        wait(confirm, "Delete did not ask first")
        confirm.click()
        waitGone(row("staging"), "the workspace was not deleted")
        wait(row("deploy"), "the other workspace went too")
        // Its hosts stay.
        showSidebarTab(.hosts)
        wait(hostRow("web-1"))
    }
}
