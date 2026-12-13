import Testing
@testable import CerberusModels

@Suite("Text search (Settings)")
struct TextSearchTests {
    @Test("A typed word matches the start of a word, not the middle")
    func wordStarts() {
        #expect(TextSearch.rank("scro", title: "Scrollback") == 0)
        #expect(TextSearch.rank("dark", title: "Light or Dark") == 0)
        #expect(TextSearch.rank("oll", title: "Scrollback") == nil)
    }

    @Test("Case and accents are ignored")
    func folding() {
        #expect(TextSearch.rank("THEME", title: "Default theme") == 0)
        #expect(TextSearch.rank("thème", title: "Default theme") == 0)
        #expect(TextSearch.rank("theme", title: "Thème par défaut") == 0)
    }

    @Test("Every typed word has to match")
    func everyWord() {
        #expect(TextSearch.rank("font size", title: "Font size") == 0)
        #expect(TextSearch.rank("font colour", title: "Font size") == nil)
    }

    @Test("A match in the title ranks above one found only in the other text")
    func titleFirst() {
        #expect(TextSearch.rank("font", title: "Font size", other: ["text"]) == 0)
        #expect(TextSearch.rank("bigger", title: "Font size", other: ["bigger", "smaller"]) == 1)
        #expect(TextSearch.rank("font bigger", title: "Font size", other: ["bigger"]) == 1)
        #expect(TextSearch.rank("font", title: "Cursor", other: ["Appearance"]) == nil)
    }

    @Test("Punctuation separates words")
    func punctuation() {
        #expect(TextSearch.words("SSH_AUTH_SOCK") == ["ssh", "auth", "sock"])
        #expect(TextSearch.words("ssh -vv") == ["ssh", "vv"])
        #expect(TextSearch.rank("auth sock", title: "SSH agent", other: ["SSH_AUTH_SOCK"]) == 1)
        #expect(TextSearch.rank("osc 52", title: "Let programs on the server change my clipboard", other: ["OSC 52"]) == 1)
    }

    @Test("A query with no words matches nothing")
    func empty() {
        #expect(TextSearch.rank("", title: "Font") == nil)
        #expect(TextSearch.rank("  - ", title: "Font") == nil)
    }
}
