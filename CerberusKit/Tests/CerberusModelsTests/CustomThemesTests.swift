import Testing
import Foundation
@testable import CerberusModels

@Suite("Custom themes and iTerm2 colour presets")
struct CustomThemesTests {
    /// A preset as iTerm2 writes it: a property list of colour dictionaries with components from 0 to 1.
    private func preset(omitting skipped: Set<String> = [], space: String = "sRGB") -> Data {
        func color(_ r: Double, _ g: Double, _ b: Double) -> [String: Any] {
            ["Red Component": r, "Green Component": g, "Blue Component": b, "Alpha Component": 1.0, "Color Space": space]
        }
        var root: [String: Any] = [
            "Background Color": color(0, 0, 0), "Foreground Color": color(1, 1, 1),
            "Cursor Color": color(1, 0, 0), "Selection Color": color(0, 0, 1),
        ]
        for n in 0..<16 { root["Ansi \(n) Color"] = color(Double(n) / 15, 0.5, 1 - Double(n) / 15) }
        for key in skipped { root[key] = nil }
        return try! PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    @Test("A preset becomes a theme: the 16 colours, the four others, light or dark, and a custom id")
    func importing() throws {
        let theme = try ITermColors.theme(from: preset(), name: "Mine")
        #expect(theme.name == "Mine" && theme.isDark && CustomThemes.isCustom(theme.id))
        #expect(theme.background.hex == 0x000000 && theme.foreground.hex == 0xFFFFFF)
        #expect(theme.cursor.hex == 0xFF0000 && theme.selection.hex == 0x0000FF)
        #expect(theme.ansi.count == 16)
        #expect(theme.ansi[0].hex == 0x0080FF && theme.ansi[15].hex == 0xFF8000)   // 0 → (0, .5, 1); 15 → (1, .5, 0)
    }

    @Test("A light background makes a light theme")
    func light() throws {
        var root = try #require(try PropertyListSerialization.propertyList(from: preset(), options: [], format: nil) as? [String: Any])
        root["Background Color"] = ["Red Component": 0.99, "Green Component": 0.96, "Blue Component": 0.89]
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        #expect(try ITermColors.theme(from: data, name: "L").isDark == false)
    }

    @Test("A preset with no cursor or selection colour gets sensible ones")
    func olderPreset() throws {
        let theme = try ITermColors.theme(from: preset(omitting: ["Cursor Color", "Selection Color"]), name: "Old")
        #expect(theme.cursor == theme.foreground)
        #expect(theme.selection != theme.background && theme.selection != theme.foreground)
    }

    @Test("What is missing, and what is not a preset, is said")
    func refusing() {
        #expect(throws: ITermColors.ImportError.missing("Ansi 3 Color")) { try ITermColors.theme(from: preset(omitting: ["Ansi 3 Color"]), name: "x") }
        #expect(throws: ITermColors.ImportError.missing("Background Color")) { try ITermColors.theme(from: preset(omitting: ["Background Color"]), name: "x") }
        #expect(throws: ITermColors.ImportError.notAColourPreset) { try ITermColors.theme(from: Data("nonsense".utf8), name: "x") }
    }

    // MARK: Separate light and dark colours, and colour spaces

    private func sRGB(_ r: Double, _ g: Double, _ b: Double) -> [String: Any] {
        ["Red Component": r, "Green Component": g, "Blue Component": b, "Color Space": "sRGB"]
    }

    /// `preset()` with `Background Color (Dark)` black and `(Light)` white, as iTerm2 writes a profile with
    /// "Use Separate Colors for Light and Dark Mode"; `separate` is that flag (nil leaves it out).
    private func splitPreset(separate: Bool?, plainBackground: Bool = true) throws -> Data {
        var root = try #require(try PropertyListSerialization.propertyList(from: preset(), options: [], format: nil) as? [String: Any])
        root["Background Color (Dark)"] = sRGB(0, 0, 0)
        root["Background Color (Light)"] = sRGB(1, 1, 1)
        root["Foreground Color (Light)"] = sRGB(0, 0, 0)
        root["Background Color"] = plainBackground ? sRGB(0.5, 0.5, 0.5) : nil
        if let separate { root["Use Separate Colors for Light and Dark Mode"] = separate }
        return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    @Test("A preset with separate light and dark colours becomes two themes, each falling back to the plain colours")
    func splitIntoTwo() throws {
        let themes = try ITermColors.themes(from: splitPreset(separate: true), name: "Mine")
        #expect(themes.map(\.name) == ["Mine (Dark)", "Mine (Light)"])
        #expect(themes[0].isDark && themes[0].background.hex == 0x000000 && themes[0].foreground.hex == 0xFFFFFF)
        #expect(!themes[1].isDark && themes[1].background.hex == 0xFFFFFF && themes[1].foreground.hex == 0x000000)
        #expect(themes[0].ansi == themes[1].ansi, "the ANSI colours have no variants here, so both take the plain ones")
        #expect(themes[0].id != themes[1].id)
    }

    @Test("Variants are ignored when the preset says it does not keep separate colours")
    func separateOff() throws {
        let themes = try ITermColors.themes(from: splitPreset(separate: false), name: "Mine")
        #expect(themes.map(\.name) == ["Mine"])
        #expect(themes[0].background.hex == 0x808080)
    }

    @Test("A preset with only the variants, and no flag, is read as separate")
    func onlyVariants() throws {
        let themes = try ITermColors.themes(from: splitPreset(separate: nil, plainBackground: false), name: "Mine")
        #expect(themes.map(\.name) == ["Mine (Dark)", "Mine (Light)"])
    }

    @Test("Colours are converted to sRGB from the space the preset names; no space means calibrated")
    func colourSpaces() {
        let (r, g, b) = (0.5, 0.3, 0.2)
        #expect(ITermColors.sRGB(red: r, green: g, blue: b, space: "sRGB").hex == 0x804D33, "sRGB is read as it is")
        let calibrated = ITermColors.sRGB(red: r, green: g, blue: b, space: "Calibrated")
        let p3 = ITermColors.sRGB(red: r, green: g, blue: b, space: "P3")
        #expect(calibrated.hex == 0x936042, "Generic RGB (0.5, 0.3, 0.2) is sRGB (147, 96, 66)")
        #expect(p3.hex == 0x88492D, "Display P3 (0.5, 0.3, 0.2) is sRGB (136, 73, 45)")
        #expect(ITermColors.sRGB(red: r, green: g, blue: b, space: nil) == calibrated)
        #expect(ITermColors.sRGB(red: 1, green: 1, blue: 1, space: "Calibrated").hex == 0xFFFFFF, "white stays white")
    }

    @Test("Themes are written and read back, and a hand-edited file cannot replace a bundled theme or repeat an id")
    func storing() throws {
        let one = CustomThemes.copy(of: ThemeCatalog.nord, named: "A"), two = CustomThemes.copy(of: ThemeCatalog.dracula, named: "B")
        #expect(CustomThemes.decode(try CustomThemes.encode([one, two])) == [one, two])

        var hijack = StoredTheme(ThemeCatalog.nord)   // keeps the id "nord"
        hijack.name = "Not Nord"
        var duplicate = StoredTheme(one); duplicate.name = "Dup"
        var broken = StoredTheme(two); broken.ansi = [1, 2, 3]
        let file = try JSONEncoder().encode([hijack, StoredTheme(one), duplicate, broken])
        let read = CustomThemes.decode(file)
        #expect(read.count == 3)
        #expect(read.allSatisfy { CustomThemes.isCustom($0.id) } && Set(read.map(\.id)).count == 3)
        #expect(CustomThemes.decode(Data("garbage".utf8)).isEmpty)
    }

    @Test("A custom theme is found by id; a missing one falls back to the default")
    func lookup() {
        let mine = CustomThemes.copy(of: ThemeCatalog.nord, named: "Mine")
        #expect(ThemeCatalog.theme(id: mine.id, custom: [mine]) == mine)
        #expect(ThemeCatalog.theme(id: mine.id).id == ThemeCatalog.defaultID)
        #expect(ThemeCatalog.resolve(hostThemeID: mine.id, defaultThemeID: nil, custom: [mine]) == mine)
        #expect(ThemeCatalog.resolve(hostThemeID: mine.id, defaultThemeID: "dracula", custom: []).id == "dracula")
        #expect(ThemeCatalog.resolve(hostThemeID: nil, defaultThemeID: mine.id, custom: [mine]) == mine)
    }
}
