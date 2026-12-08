import Testing
import AppKit
import CerberusModels
@testable import CerberusTerminal

@Suite("Installed fonts")
struct InstalledFontsTests {
    private let fonts = InstalledFonts.load()

    @Test("Far more than a handful are offered")
    func plenty() {
        #expect(fonts.all.count > 20)
        #expect(fonts.other.count > 10)
    }

    @Test("The system monospaced font is first, and fixed-width fonts come before the rest")
    func ordering() {
        #expect(fonts.monospaced.first?.postScriptName == TerminalAppearance.systemMonospacedName)
        let monoAreFixed = fonts.monospaced.allSatisfy { $0.isFixedWidth }
        let otherAreNot = fonts.other.allSatisfy { !$0.isFixedWidth }
        #expect(monoAreFixed)
        #expect(otherAreNot)
    }

    @Test("Common fonts that ship with macOS are there")
    func commonFonts() {
        let labels = Set(fonts.all.map(\.label))
        #expect(labels.contains("Menlo"))
        #expect(labels.contains("Courier New"))
        #expect(labels.contains("Helvetica"))
        let monoLabels = fonts.monospaced.map(\.label)
        #expect(monoLabels.contains("Menlo"))
    }

    @Test("Every entry can actually be loaded by the name that is stored")
    func loadable() {
        for entry in fonts.all where entry.postScriptName != TerminalAppearance.systemMonospacedName {
            #expect(NSFont(name: entry.postScriptName, size: 13) != nil, "\(entry.label) → \(entry.postScriptName)")
        }
    }

    @Test("One entry per family, sorted, with no duplicates")
    func unique() {
        let ids = fonts.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        let rest = fonts.other.map(\.label)
        let sorted = rest.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        #expect(rest == sorted)
    }

    @Test("A font chosen before is still recognised; an unknown one is not")
    func contains() {
        #expect(fonts.contains("Menlo-Regular"))
        #expect(fonts.contains(TerminalAppearance.systemMonospacedName))
        #expect(!fonts.contains("NoSuchFont-Regular"))
    }

    @Test("Choosing a listed font gives a terminal that font")
    func appearanceUsesIt() throws {
        let menlo = try #require(fonts.monospaced.first(where: { $0.label == "Menlo" }))
        let appearance = TerminalAppearance(theme: ThemeCatalog.theme(id: nil), fontName: menlo.postScriptName, fontSize: 14)
        #expect(appearance.font.fontName == menlo.postScriptName)
    }
}
