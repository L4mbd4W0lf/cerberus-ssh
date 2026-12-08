import AppKit

/// Option+← and Option+→ jump a word, as they do in Terminal.app.
///
/// SwiftTerm sends them in the xterm form, `ESC [1;3D` and `ESC [1;3C`. Line editors bind those only when
/// configured to: libedit (the `mysql` client, `sftp`, and others) and a stock readline print `;3D` instead.
/// Every one of them binds the Meta form, `ESC b` and `ESC f`, out of the box, so that is what is sent here.
///
/// The xterm form is left alone when it carries more than Option (Shift, Control), when Option is not acting as
/// Meta, and when the program has asked for the kitty keyboard protocol, which reports keys in its own form.
/// It is an experimental feature, used only when ``TerminalBehavior/optionArrowWordJump`` is on.
enum OptionArrowKeys {
    static let wordBack: [UInt8] = [0x1b, 0x62]     // ESC b
    static let wordForward: [UInt8] = [0x1b, 0x66]  // ESC f

    /// The bytes to send instead of SwiftTerm's own, or `nil` to let SwiftTerm handle the key.
    static func bytes(
        key: String?,
        modifiers: NSEvent.ModifierFlags,
        optionAsMeta: Bool,
        keyboardProtocolActive: Bool,
        composing: Bool
    ) -> [UInt8]? {
        guard optionAsMeta, !keyboardProtocolActive, !composing,
              modifiers.intersection(.deviceIndependentFlagsMask)
                  .subtracting([.numericPad, .function, .capsLock]) == .option,
              let scalar = key?.unicodeScalars.first else { return nil }
        switch Int(scalar.value) {
        case NSLeftArrowFunctionKey: return wordBack
        case NSRightArrowFunctionKey: return wordForward
        default: return nil
        }
    }
}
