import SwiftUI

/// Features still being tried out. Each is off until turned on here, and may change or go away. They are kept in
/// the user defaults.
enum ExperimentalSettings {
    static let optionArrowWordJumpKey = "experimentalOptionArrowWordJump"
}

struct ExperimentalSettingsView: View {
    @AppStorage(ExperimentalSettings.optionArrowWordJumpKey)
    private var jumpsWordsWithOptionArrows = false

    var body: some View {
        Form {
            Section {
                Text(
                    "These features are still being tried out. They are off until you turn them on, and may change or be removed in a later version."
                )
                .font(.caption).foregroundStyle(.secondary)
            }

            Section("Terminal") {
                Toggle("Option-Left and Option-Right jump a word", isOn: $jumpsWordsWithOptionArrows)
                    .settingsAnchor(.optionArrows)
                    .accessibilityIdentifier("experimental-option-arrow-word-jump")
                Text(
                    "Sends the word motions that line editors understand out of the box (Esc-B and Esc-F, as Terminal.app does), so word jumps also work in programs such as the mysql client. With this off, the xterm form is sent, which some of them show as \u{201C};3D\u{201D}. Takes effect in open terminals straight away."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
