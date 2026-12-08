import AppKit
import Testing
@testable import CerberusTerminal

@Suite struct OptionArrowKeysTests {
    private let left = String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!)
    private let right = String(UnicodeScalar(UInt16(NSRightArrowFunctionKey))!)
    // AppKit marks arrow keys as function and numeric-pad keys.
    private let arrowFlags: NSEvent.ModifierFlags = [.numericPad, .function]

    private func bytes(_ key: String, _ modifiers: NSEvent.ModifierFlags,
                       optionAsMeta: Bool = true, keyboardProtocolActive: Bool = false,
                       composing: Bool = false) -> [UInt8]? {
        OptionArrowKeys.bytes(key: key, modifiers: modifiers, optionAsMeta: optionAsMeta,
                              keyboardProtocolActive: keyboardProtocolActive, composing: composing)
    }

    @Test func optionArrowsSendMetaWordMotions() {
        #expect(bytes(left, arrowFlags.union(.option)) == [0x1b, 0x62])
        #expect(bytes(right, arrowFlags.union(.option)) == [0x1b, 0x66])
        #expect(bytes(left, arrowFlags.union([.option, .capsLock])) == [0x1b, 0x62])
    }

    @Test func otherModifierCombinationsAreLeftToSwiftTerm() {
        #expect(bytes(left, arrowFlags) == nil)
        #expect(bytes(left, arrowFlags.union([.option, .shift])) == nil)
        #expect(bytes(left, arrowFlags.union([.option, .control])) == nil)
        #expect(bytes(left, arrowFlags.union([.option, .command])) == nil)
        #expect(bytes("b", .option) == nil)
    }

    @Test func leftToSwiftTermWhenOptionIsNotMetaOrKeysAreReportedOtherwise() {
        #expect(bytes(left, arrowFlags.union(.option), optionAsMeta: false) == nil)
        #expect(bytes(left, arrowFlags.union(.option), keyboardProtocolActive: true) == nil)
        #expect(bytes(left, arrowFlags.union(.option), composing: true) == nil)
    }
}
