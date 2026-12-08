import Testing
import Foundation
@testable import CerberusModels

@Suite("Sidebar search")
struct SidebarSearchTests {
    private let web = SidebarSearch.Fields(
        name: "Web 01", hostname: "web01.example.com", username: "deploy",
        folderPath: ["Production", "EU"], tags: ["prod", "eu-west", "nginx"]
    )

    private func match(_ text: String, _ fields: SidebarSearch.Fields? = nil) -> Bool {
        SidebarSearch.matches(SidebarSearch.parse(text), fields ?? web)
    }

    @Test("Words and #tags are told apart")
    func parsing() {
        let q = SidebarSearch.parse("  #Prod db  #eu ")
        #expect(q.tags == ["prod", "eu"])
        #expect(q.terms == ["db"])
        #expect(SidebarSearch.parse("").isEmpty)
        #expect(SidebarSearch.parse("   ").isEmpty)
    }

    @Test("A lone # is the start of a tag, not a filter")
    func loneHash() {
        #expect(SidebarSearch.parse("#").isEmpty)
        #expect(match("#"))
    }

    @Test("Words match name, address, user, group and tags, ignoring case and accents")
    func words() {
        #expect(match("web"))
        #expect(match("EXAMPLE.com"))
        #expect(match("deploy"))
        #expect(match("production"))
        #expect(match("nginx"))
        #expect(!match("database"))
        #expect(match("wéb"))
    }

    @Test("Every word must match")
    func allWords() {
        #expect(match("web deploy"))
        #expect(!match("web postgres"))
    }

    @Test("A #tag matches from the start of a tag, so the list narrows as you type")
    func tagPrefix() {
        #expect(match("#pr"))
        #expect(match("#prod"))
        #expect(match("#eu"))          // eu-west
        #expect(!match("#west"))       // not the start of any tag
        #expect(!match("#staging"))
    }

    @Test("Several tags must all be present")
    func severalTags() {
        #expect(match("#prod #nginx"))
        #expect(!match("#prod #redis"))
    }

    @Test("A tag and words combine")
    func combined() {
        #expect(match("#prod web"))
        #expect(!match("#prod database"))
        #expect(!match("#staging web"))
    }

    @Test("#word is a tag only: it does not match a host that merely mentions the word")
    func tagIsNotText() {
        let host = SidebarSearch.Fields(name: "prod-db", hostname: "db", tags: ["db"])
        #expect(!match("#prod", host))
        #expect(match("prod", host))
    }

    @Test("Words also match a host's notes, but a #tag does not")
    func notes() {
        let host = SidebarSearch.Fields(name: "web", hostname: "web.example.com", tags: ["prod"], notes: "Failover for the Dublin cluster")
        #expect(match("dublin", host))
        #expect(match("web failover", host))
        #expect(!match("dublin", web))
        #expect(!match("#dublin", host))
    }

    @Test("Empty search matches everything")
    func empty() { #expect(match("")) }
}

@Suite("Tab drag outcome")
struct TabDragOutcomeTests {
    @Test("Let go outside every window, a tab becomes a window")
    func outside() {
        #expect(TabDragOutcome.decide(dropWasHandled: false, releasedOverAppWindow: false, tabsInSourceWindow: 3, sourceIsTerminalWindow: false) == .openInNewWindow)
    }

    @Test("A drop one of our views took is left to that view")
    func handled() {
        #expect(TabDragOutcome.decide(dropWasHandled: true, releasedOverAppWindow: false, tabsInSourceWindow: 3, sourceIsTerminalWindow: false) == .nothing)
    }

    @Test("Let go over our own window but not on a target, nothing happens")
    func overOwnWindow() {
        #expect(TabDragOutcome.decide(dropWasHandled: false, releasedOverAppWindow: true, tabsInSourceWindow: 3, sourceIsTerminalWindow: false) == .nothing)
    }

    @Test("The main window's only tab can be pulled out")
    func onlyTabOfMainWindow() {
        #expect(TabDragOutcome.decide(dropWasHandled: false, releasedOverAppWindow: false, tabsInSourceWindow: 1, sourceIsTerminalWindow: false) == .openInNewWindow)
    }

    @Test("A terminal window's only tab is not worth moving to an identical window")
    func onlyTabOfTerminalWindow() {
        #expect(TabDragOutcome.decide(dropWasHandled: false, releasedOverAppWindow: false, tabsInSourceWindow: 1, sourceIsTerminalWindow: true) == .nothing)
        #expect(TabDragOutcome.decide(dropWasHandled: false, releasedOverAppWindow: false, tabsInSourceWindow: 2, sourceIsTerminalWindow: true) == .openInNewWindow)
    }
}
