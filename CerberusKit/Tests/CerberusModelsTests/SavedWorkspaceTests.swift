import Testing
import Foundation
import SwiftData
@testable import CerberusModels

@MainActor
@Suite("Saved workspaces")
struct SavedWorkspaceTests {
    private func makeContext() throws -> ModelContext { ModelContext(try CerberusSchema.localContainer(inMemory: true)) }

    /// Three panes: `a` on the left, `b` above `c` on the right.
    private func threePanes() -> (layout: PaneLayout, a: UUID, b: UUID, c: UUID) {
        let a = UUID(), b = UUID(), c = UUID()
        let layout = PaneLayout(leaf: a)
            .splitting(a, axis: .horizontal, with: b)
            .splitting(b, axis: .vertical, with: c)
        return (layout, a, b, c)
    }

    @Test("Hosts keep their order, and a host can be in the list twice")
    func orderedHosts() throws {
        let context = try makeContext()
        let one = SSHHost(name: "one", hostname: "one.example"), two = SSHHost(name: "two", hostname: "two.example")
        context.insert(one); context.insert(two)
        let workspace = SavedWorkspace(name: "deploy", hostIDs: [two.id, one.id, two.id])
        context.insert(workspace)
        try context.save()

        let fetched = try #require(try context.fetch(FetchDescriptor<SavedWorkspace>()).first)
        #expect(fetched.hostIDs == [two.id, one.id, two.id])
        let byID = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<SSHHost>()).map { ($0.id, $0) })
        #expect(fetched.resolveHosts(byID).map { $0?.name } == ["two", "one", "two"])
    }

    @Test("A host deleted since is kept in the list but resolves to nothing")
    func deletedHost() throws {
        let context = try makeContext()
        let kept = SSHHost(name: "kept", hostname: "k.example"), gone = SSHHost(name: "gone", hostname: "g.example")
        context.insert(kept); context.insert(gone)
        let workspace = SavedWorkspace(name: "w", hostIDs: [gone.id, kept.id])
        context.insert(workspace)
        try context.save()
        context.delete(gone)
        try context.save()

        let byID = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<SSHHost>()).map { ($0.id, $0) })
        #expect(workspace.hostIDs.count == 2)
        #expect(workspace.resolveHosts(byID).map { $0?.name } == [nil, "kept"])
    }

    @Test("How it opens is kept as text, and an unknown value reads as the default")
    func opening() {
        let workspace = SavedWorkspace(opening: .newWindowPanes)
        #expect(workspace.opening == .newWindowPanes && workspace.opening.opensNewWindow && workspace.opening.opensAsPanes)
        workspace.openingRawValue = "somethingNewer"
        #expect(workspace.opening == .currentWindowTabs)
        for opening in WorkspaceOpening.allCases {
            #expect(WorkspaceOpening(newWindow: opening.opensNewWindow, panes: opening.opensAsPanes) == opening)
        }
    }

    @Test("A tab's layout is saved by pane position and rebuilt with new sessions in the same shape")
    func layoutRoundTrip() throws {
        let (layout, _, _, _) = threePanes()
        let resized = layout.settingRatio(0.3, forSplit: {
            guard case .split(let id, _, _, _, _) = layout.root else { return UUID() }
            return id
        }())
        let saved = SavedPaneLayout(resized)
        #expect(saved.panes == [0, 1, 2])
        #expect(saved == .split(axis: .horizontal, ratio: 0.3, first: .pane(0),
                                second: .split(axis: .vertical, ratio: 0.5, first: .pane(1), second: .pane(2))))

        let sessions = [UUID(), UUID(), UUID()]
        let rebuilt = try #require(saved.paneLayout(sessions: sessions))
        #expect(rebuilt.leaves == sessions)
        #expect(SavedPaneLayout(rebuilt) == saved)
    }

    @Test("A skipped host's pane is left out and its neighbour takes the space")
    func skippedPane() throws {
        let saved = SavedPaneLayout(threePanes().layout)
        let a = UUID(), c = UUID()
        let rebuilt = try #require(saved.paneLayout(sessions: [a, nil, c]))
        #expect(rebuilt.leaves == [a, c])
        guard case .split(_, let axis, _, .leaf(a), .leaf(c)) = rebuilt.root else {
            Issue.record("expected a over c side by side, got \(rebuilt.root)")
            return
        }
        #expect(axis == .horizontal)
        #expect(saved.paneLayout(sessions: [nil, nil, nil]) == nil)
    }

    @Test("A layout that does not fit the host list is not used")
    func layoutMustFit() {
        let saved = SavedPaneLayout(threePanes().layout)
        #expect(saved.fits(paneCount: 3) && !saved.fits(paneCount: 2) && !saved.fits(paneCount: 4))
        #expect(saved.paneLayout(sessions: [UUID(), UUID()]) == nil)
        #expect(!SavedPaneLayout.split(axis: .horizontal, ratio: 0.5, first: .pane(0), second: .pane(0)).fits(paneCount: 2))

        let workspace = SavedWorkspace(hostIDs: [UUID(), UUID(), UUID()], layout: saved)
        #expect(workspace.layout == saved)
        workspace.hostIDs.append(UUID())
        #expect(workspace.layout == nil, "a layout for three panes is not read for four hosts")
    }

    @Test("Changing the hosts drops the saved layout; setting the same hosts keeps it")
    func setHosts() {
        let ids = [UUID(), UUID(), UUID()]
        let saved = SavedPaneLayout(threePanes().layout)
        let workspace = SavedWorkspace(hostIDs: ids, layout: saved)
        workspace.setHosts(ids)
        #expect(workspace.layout == saved)
        workspace.setHosts([ids[2], ids[0], ids[1]])
        #expect(workspace.layoutData == nil && workspace.layout == nil)
    }

    @Test("An even layout gives every pane about the same room, within the divider limits")
    func evenLayout() throws {
        #expect(SavedPaneLayout.even(count: 0) == nil)
        #expect(SavedPaneLayout.even(count: 1) == .pane(0))
        for count in 1...9 {
            let even = try #require(SavedPaneLayout.even(count: count))
            #expect(even.panes == Array(0..<count))
            let layout = try #require(even.paneLayout(sessions: (0..<count).map { _ in UUID() }))
            let frames = layout.geometry(in: CGRect(x: 0, y: 0, width: 1200, height: 1200), dividerThickness: 0).panes.values
            let areas = frames.map { $0.width * $0.height }
            #expect(areas.max()! <= areas.min()! * 2.01, "\(count) panes: \(areas)")
            func ratios(_ node: SavedPaneLayout) -> [Double] {
                if case .split(_, let ratio, let first, let second) = node { return [ratio] + ratios(first) + ratios(second) }
                return []
            }
            #expect(ratios(even).allSatisfy { $0 >= PaneLayout.minimumRatio && $0 <= PaneLayout.maximumRatio })
        }
    }

    @Test("What each host types on connect goes with it by position, and is always as long as the host list")
    func startups() {
        let a = UUID(), b = UUID(), c = UUID()
        let workspace = SavedWorkspace(hostIDs: [a, b, c], startups: [.command("cd /srv"), nil, .snippet(c)])
        #expect(workspace.startups == [.command("cd /srv"), nil, .snippet(c)])
        workspace.hostIDs.append(UUID())
        #expect(workspace.startups == [.command("cd /srv"), nil, .snippet(c), nil])
        workspace.setHosts([b, a], startups: [nil, .command("top")])
        #expect(workspace.startups == [nil, .command("top")])
        workspace.setHosts([b, a], startups: [nil, nil])
        #expect(workspace.startupData == nil, "nothing to send is stored as nothing")
    }

    @Test("A command is sent with Return; a snippet as the palette sends it, blanks at their defaults")
    func startupBytes() throws {
        #expect(PaneStartup.command("  tail -f /var/log/syslog \n").bytes(snippets: [:]) == Array("tail -f /var/log/syslog\r".utf8))
        #expect(PaneStartup.command("   ").bytes(snippets: [:]) == nil)
        let snippet = Snippet(title: "logs", body: "cd {{dir:/srv}}\nls", sendNewline: false)
        #expect(PaneStartup.snippet(snippet.id).bytes(snippets: [snippet.id: snippet]) == Array("cd /srv\rls".utf8))
        #expect(PaneStartup.snippet(UUID()).bytes(snippets: [snippet.id: snippet]) == nil, "a deleted snippet sends nothing")
    }
}
