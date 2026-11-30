import XCTest

/// Settings ▸ Experimental ▸ "Option-Left and Option-Right jump a word" makes Option+← and Option+→ send `ESC b`
/// and `ESC f`, the word motions every line editor binds out of the box (libedit, as in the `mysql` client, does
/// not bind the xterm form, `ESC [1;3D`, and prints `;3D`). `cat -v` on the server shows exactly what arrived.
final class LiveOptionArrowTests: CerberusUITestCase {
    private var screen: String {
        let terminal = mainWindow.textViews.matching(NSPredicate(format: "label BEGINSWITH 'Terminal'")).firstMatch
        return terminal.value as? String ?? ""
    }

    private func pressOptionArrows() {
        app.typeKey(.leftArrow, modifierFlags: .option)
        app.typeKey(.rightArrow, modifierFlags: .option)
        app.typeText("\n")
    }

    @MainActor func testTheExperimentalSettingSwitchesOptionArrowsToWordMotions() throws {
        try startServer()
        launchConnected("live-1")
        run("cat -v")

        // Off, as it starts: SwiftTerm's xterm form.
        pressOptionArrows()
        eventually("with the setting off, the server did not receive the xterm form") {
            screen.contains("^[[1;3D^[[1;3C")
        }
        XCTAssertFalse(screen.contains("^[b"), "word motions were sent with the setting off")

        setSwitch("experimental-option-arrow-word-jump", on: true, in: "Experimental")
        waitGone(settingsWindow, "Settings did not close")

        pressOptionArrows()
        eventually("with the setting on, the server did not receive ESC b, ESC f") { screen.contains("^[b^[f") }
        app.typeKey("c", modifierFlags: .control)
    }
}
