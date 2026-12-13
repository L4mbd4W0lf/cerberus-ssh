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

    // MARK: Making and editing

    private var editor: XCUIElement { mainWindow.sheets.firstMatch }

    private func caption(_ name: String) -> String { row(name).label + " " + (row(name).value as? String ?? "") }

    private func pickHost(_ name: String) {
        editor.buttons["workspace-editor-add-host"].click()
        let choice = app.buttons["workspace-host-picker-\(name)"]
        wait(choice, "\(name) is not in the host picker")
        choice.click()
        // Closed by a click outside it: Escape goes wherever the keyboard is, which need not be the picker.
        editor.staticTexts.matching(NSPredicate(format: "value IN %@ OR label IN %@", ["New Workspace", "Edit Workspace"], ["New Workspace", "Edit Workspace"])).firstMatch.click()
        waitGone(choice)
    }

    @MainActor func testThePlusButtonMakesAWorkspaceFromChosenHosts() {
        launch()
        showSidebarTab(.workspaces)
        let add = element("workspace-add")
        wait(add, "no + button")
        add.click()
        wait(editor, "the editor did not open")
        XCTAssertFalse(editor.buttons["workspace-editor-save"].isEnabled, "a workspace with no name or hosts can be saved")

        let name = editor.textFields["workspace-editor-name"]
        name.click()
        name.typeText("night shift")
        pickHost("db-1")
        pickHost("web-1")
        wait(editor.descendants(matching: .any)["workspace-editor-host-db-1"])
        wait(editor.descendants(matching: .any)["workspace-editor-host-web-1"])
        editor.buttons["workspace-editor-save"].click()
        waitGone(editor)

        wait(row("night shift"), "the new workspace is not listed")
        XCTAssertTrue(caption("night shift").contains("2 hosts · Tabs"), caption("night shift"))
        // In the order chosen.
        row("night shift").doubleClick()
        wait(tab("db-1")); wait(tab("web-1"))
        let tabs = mainWindow.buttons.matching(NSPredicate(format: "label ENDSWITH ', Close tab'")).allElementsBoundByIndex
        XCTAssertEqual(tabs.map(\.label), ["db-1, Close tab", "web-1, Close tab"])
    }

    @MainActor func testEditChangesHowItOpensAndRemovesAHost() {
        launchWith([("deploy", ["web-1", "web-2", "no-such-host"], "currentWindowPanes")])
        wait(row("deploy"))
        row("deploy").rightClick()
        chooseContextItem("Edit…")
        wait(editor, "Edit… did not open the editor")
        // The host deleted since is shown as such, and can be removed.
        let missing = editor.descendants(matching: .any)["workspace-editor-host-missing"]
        wait(missing, "the deleted host is not shown")
        missing.buttons.firstMatch.click()
        waitGone(missing)

        let opening = editor.popUpButtons["workspace-editor-opening"]
        opening.click()
        app.menuItems["New Window + Tabs"].click()
        editor.buttons["workspace-editor-save"].click()
        waitGone(editor)
        eventually("the row does not show the change") {
            let text = self.caption("deploy")
            return text.contains("2 hosts · Tabs, new window") && !text.contains("missing")
        }
    }

    @MainActor func testATabIsSavedAsAWorkspaceWithItsPanes() {
        launchWith([("trio", ["web-1", "web-2", "db-1"], "currentWindowPanes")])
        wait(row("trio"))
        row("trio").doubleClick()
        let opened = tab("trio", panes: 3)
        wait(opened)

        opened.rightClick()
        chooseContextItem("Save as Workspace…")
        wait(editor, "Save as Workspace… did not open the editor")
        let name = editor.textFields["workspace-editor-name"]
        XCTAssertEqual(name.value as? String, "trio", "not named after the tab")
        for host in ["web-1", "web-2", "db-1"] { wait(editor.descendants(matching: .any)["workspace-editor-host-\(host)"]) }
        XCTAssertEqual(editor.popUpButtons["workspace-editor-opening"].value as? String, "Current Window + Panes")
        let note = editor.staticTexts["workspace-editor-layout-note"]
        XCTAssertTrue(((note.value as? String) ?? note.label).contains("as they were in the tab"), "the tab's split is not kept")

        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("trio again")
        editor.buttons["workspace-editor-save"].click()
        waitGone(editor)

        wait(row("trio again"), "the saved workspace is not listed")
        row("trio again").doubleClick()
        wait(tab("trio again", panes: 3), "it did not open as the tab's three panes")
    }

    @MainActor func testAOnePaneTabIsSavedToOpenAsTabs() {
        launchWith([("single", ["web-1"], "currentWindowTabs")])
        wait(row("single"))
        row("single").doubleClick()
        wait(tab("web-1"))
        tab("web-1").rightClick()
        chooseContextItem("Save as Workspace…")
        wait(editor, "Save as Workspace… did not open the editor")
        XCTAssertEqual(editor.textFields["workspace-editor-name"].value as? String, "web-1")
        XCTAssertEqual(editor.popUpButtons["workspace-editor-opening"].value as? String, "Current Window + Tabs")
        XCTAssertFalse(editor.staticTexts["workspace-editor-layout-note"].exists, "a note about panes for a workspace of tabs")
        editor.buttons["Cancel"].click()
        waitGone(editor)
    }

    @MainActor func testTheEditorKeepsACommandForEachHostAndBroadcastOnOpen() {
        options.snippets = [(title: "Disk use", body: "df -h")]
        launchWith([("deploy", ["web-1", "db-1"], "currentWindowPanes")])
        wait(row("deploy"))
        row("deploy").rightClick()
        chooseContextItem("Edit…")
        wait(editor)

        let first = editor.textFields["workspace-editor-command-1"]
        wait(first, "no command field for the first host")
        first.click()
        first.typeText("cd /srv/app")
        // The second sends a snippet instead.
        editor.descendants(matching: .any)["workspace-editor-snippet-2"].click()
        app.menuItems["Disk use"].click()
        wait(editor.staticTexts["Snippet: Disk use"], "the chosen snippet is not shown")
        let broadcast = editor.checkBoxes["workspace-editor-broadcast"]
        wait(broadcast, "no broadcast switch for a workspace of panes")
        broadcast.click()
        editor.buttons["workspace-editor-save"].click()
        waitGone(editor)

        // Reopened, it has kept all three.
        row("deploy").rightClick()
        chooseContextItem("Edit…")
        wait(editor)
        XCTAssertEqual(editor.textFields["workspace-editor-command-1"].value as? String, "cd /srv/app")
        wait(editor.staticTexts["Snippet: Disk use"], "the snippet was not kept")
        XCTAssertEqual(editor.checkBoxes["workspace-editor-broadcast"].value as? Int, 1, "broadcast on open was not kept")
        editor.buttons["Cancel"].click()
    }

    // MARK: Elsewhere in the app

    @MainActor func testQuickConnectFindsAWorkspaceByNameAndOpensIt() {
        options.workspaces = [("deploy", ["web-1", "db-1"], "currentWindowPanes")]
        launch()
        wait(hostRow("web-1"))
        app.typeKey("k", modifierFlags: .command)
        wait(element("quick-connect-dropdown"))
        // Not before anything is typed: then the list is recent hosts.
        wait(element("quick-connect-row-web-1"))
        XCTAssertFalse(element("quick-connect-workspace-deploy").exists, "a workspace is offered before anything is typed")

        app.typeText("deplo")
        wait(element("quick-connect-workspace-deploy"), "the workspace is not found by its name")
        app.typeKey(.return, modifierFlags: [])
        wait(tab("deploy", panes: 2), "Return did not open the workspace its own way")
    }

    @MainActor func testTheSessionMenuOpensAWorkspace() {
        options.workspaces = [("pair", ["web-1", "db-1"], "currentWindowTabs")]
        launch()
        wait(hostRow("web-1"))
        app.menuBars.menuBarItems["Session"].click()
        let submenu = app.menuBars.menuItems["Open Workspace"]
        wait(submenu, "no Open Workspace in the Session menu")
        submenu.hover()
        let item = app.menuBars.menuItems["pair"]
        wait(item, "the workspace is not in the menu")
        item.click()
        wait(tab("web-1")); wait(tab("db-1"))
    }
}
