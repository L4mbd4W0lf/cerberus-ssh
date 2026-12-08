import Testing
@testable import CerberusModels

@Suite("Cursor and Reduce Motion")
struct CursorMotionTests {
    @Test("Every blinking style has a steady twin of the same shape, and steady ones are unchanged")
    func steadyTwins() {
        #expect(TerminalCursorStyle.blinkBlock.steady == .steadyBlock)
        #expect(TerminalCursorStyle.blinkUnderline.steady == .steadyUnderline)
        #expect(TerminalCursorStyle.blinkBar.steady == .steadyBar)
        for style in TerminalCursorStyle.allCases where !style.rawValue.hasPrefix("blink") { #expect(style.steady == style) }
        for style in TerminalCursorStyle.allCases { #expect(!style.steady.rawValue.hasPrefix("blink")) }
    }

    @Test("The preference is used as it is unless Reduce Motion is on")
    func respectsTheSetting() {
        #expect(TerminalCursorStyle.blinkBar.respectingReduceMotion(false) == .blinkBar)
        #expect(TerminalCursorStyle.blinkBar.respectingReduceMotion(true) == .steadyBar)
    }
}
