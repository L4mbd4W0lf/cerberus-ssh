import Testing
import Foundation
@testable import CerberusModels

@Suite("Pane drop zones")
struct PaneDropZoneTests {
    private let frame = CGRect(x: 0, y: 0, width: 1000, height: 600)

    private func zone(_ x: Double, _ y: Double) -> PaneDropZone? { PaneDropZone.zone(at: CGPoint(x: x, y: y), in: frame) }

    @Test("Right of centre splits right, left of centre splits left")
    func horizontal() {
        #expect(zone(800, 300) == .right)
        #expect(zone(200, 300) == .left)
    }

    @Test("Below centre splits below, above centre splits above")
    func vertical() {
        #expect(zone(500, 550) == .bottom)
        #expect(zone(500, 50) == .top)
    }

    @Test("The zones meet on the diagonals, by share of width and height")
    func diagonals() {
        // 100 points right of centre is 10% of the width; 100 down is about 17% of the height.
        #expect(zone(600, 400) == .bottom)
        #expect(zone(700, 350) == .right)    // 20% across, 8% down
        #expect(zone(300, 250) == .left)
        #expect(zone(450, 100) == .top)
    }

    @Test("Dead centre goes right, so a drop is never refused")
    func centre() { #expect(zone(500, 300) == .right) }

    @Test("An empty area has no zone")
    func empty() { #expect(PaneDropZone.zone(at: .zero, in: .zero) == nil) }

    @Test("A pane away from the corner is judged from its own centre")
    func offsetFrame() {
        let pane = CGRect(x: 500, y: 300, width: 500, height: 300)
        #expect(PaneDropZone.zone(at: CGPoint(x: 600, y: 450), in: pane) == .left)
        #expect(PaneDropZone.zone(at: CGPoint(x: 900, y: 450), in: pane) == .right)
        #expect(PaneDropZone.zone(at: CGPoint(x: 750, y: 580), in: pane) == .bottom)
    }

    @Test("Axis and order follow the side")
    func axisAndOrder() {
        #expect(PaneDropZone.right.axis == .horizontal && !PaneDropZone.right.isBefore)
        #expect(PaneDropZone.left.axis == .horizontal && PaneDropZone.left.isBefore)
        #expect(PaneDropZone.bottom.axis == .vertical && !PaneDropZone.bottom.isBefore)
        #expect(PaneDropZone.top.axis == .vertical && PaneDropZone.top.isBefore)
    }

    @Test("The highlight is the half of the pane the tab would take")
    func highlight() {
        #expect(PaneDropZone.right.highlight(in: frame) == CGRect(x: 500, y: 0, width: 500, height: 600))
        #expect(PaneDropZone.top.highlight(in: frame) == CGRect(x: 0, y: 0, width: 1000, height: 300))
        let pane = CGRect(x: 500, y: 300, width: 500, height: 300)
        #expect(PaneDropZone.left.highlight(in: pane) == CGRect(x: 500, y: 300, width: 250, height: 300))
        #expect(PaneDropZone.bottom.highlight(in: pane) == CGRect(x: 500, y: 450, width: 500, height: 150))
    }

    @Test("Inserting before puts the dropped panes first, left or above")
    func insertBefore() {
        let a = UUID(), b = UUID()
        let bounds = CGRect(x: 0, y: 0, width: 1006, height: 606)
        let left = PaneLayout(leaf: a).inserting(PaneLayout(leaf: b), beside: a, axis: .horizontal, before: true)
        #expect(left.leaves == [b, a])
        #expect(left.geometry(in: bounds).panes[b]!.maxX <= left.geometry(in: bounds).panes[a]!.minX)
        let above = PaneLayout(leaf: a).inserting(PaneLayout(leaf: b), beside: a, axis: .vertical, before: true)
        #expect(above.leaves == [b, a])
        #expect(above.geometry(in: bounds).panes[b]!.maxY <= above.geometry(in: bounds).panes[a]!.minY)
    }
}

@Suite("Finding the pane a tab is dropped on")
struct PaneDropTargetTests {
    private let a = UUID(), b = UUID(), c = UUID()
    /// `a` on the left; `b` above `c` on the right, as after dropping a tab on the right and then one below that.
    private var panes: [UUID: CGRect] {
        PaneLayout(leaf: a).splitting(a, axis: .horizontal, with: b).splitting(b, axis: .vertical, with: c)
            .geometry(in: CGRect(x: 0, y: 0, width: 1006, height: 606)).panes
    }

    @Test("The pane under the pointer is the target, and the side is judged within it")
    func paneUnderPointer() {
        let bottomRight = PaneDropTarget.find(at: CGPoint(x: 950, y: 450), in: panes)
        #expect(bottomRight?.pane == c && bottomRight?.zone == .right)
        #expect(bottomRight?.highlight == PaneDropZone.right.highlight(in: panes[c]!))
        let topRightBelow = PaneDropTarget.find(at: CGPoint(x: 750, y: 280), in: panes)
        #expect(topRightBelow?.pane == b && topRightBelow?.zone == .bottom)
        let leftRight = PaneDropTarget.find(at: CGPoint(x: 450, y: 300), in: panes)
        #expect(leftRight?.pane == a && leftRight?.zone == .right)
    }

    @Test("On a divider the nearest pane is the target")
    func onDivider() {
        // The vertical divider is at x 500...506; a little left of its middle is nearer a.
        #expect(PaneDropTarget.find(at: CGPoint(x: 501, y: 100), in: panes)?.pane == a)
        #expect(PaneDropTarget.find(at: CGPoint(x: 505, y: 100), in: panes)?.pane == b)
    }

    @Test("Over the pane being dragged there is no target")
    func excluded() {
        #expect(PaneDropTarget.find(at: CGPoint(x: 950, y: 450), in: panes, excluding: c) == nil)
        #expect(PaneDropTarget.find(at: CGPoint(x: 100, y: 300), in: panes, excluding: c)?.pane == a)
    }

    @Test("No panes, no target")
    func none() { #expect(PaneDropTarget.find(at: .zero, in: [:]) == nil) }
}

@Suite("Putting a tab's panes beside one pane")
struct InsertingTests {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
    private let bounds = CGRect(x: 0, y: 0, width: 1006, height: 606)

    /// `a` on the left; `b` above `c` on the right. Stored, as every split made gets a new id.
    private let layout: PaneLayout

    init() {
        layout = PaneLayout(leaf: a).splitting(a, axis: .horizontal, with: b).splitting(b, axis: .vertical, with: c)
    }

    @Test("Each side of a pane deep in the tree splits only that pane", arguments: [
        (PaneLayout.Axis.horizontal, false), (.horizontal, true), (.vertical, false), (.vertical, true),
    ])
    func everySide(axis: PaneLayout.Axis, before: Bool) {
        let before0 = layout.geometry(in: bounds).panes
        let result = layout.inserting(PaneLayout(leaf: d), beside: c, axis: axis, before: before)
        let panes = result.geometry(in: bounds).panes
        #expect(result.leaves == [a, b] + (before ? [d, c] : [c, d]))
        // a and b are where they were; c and d share what c had.
        #expect(panes[a] == before0[a] && panes[b] == before0[b])
        #expect(before0[c]!.contains(panes[c]!) && before0[c]!.contains(panes[d]!))
        switch (axis, before) {
        case (.horizontal, false): #expect(panes[d]!.minX >= panes[c]!.maxX)
        case (.horizontal, true): #expect(panes[d]!.maxX <= panes[c]!.minX)
        case (.vertical, false): #expect(panes[d]!.minY >= panes[c]!.maxY)
        case (.vertical, true): #expect(panes[d]!.maxY <= panes[c]!.minY)
        }
    }

    @Test("A split tab keeps its own arrangement, as one part of the split")
    func keepsSubtree() {
        let other = PaneLayout(leaf: d).splitting(d, axis: .vertical, with: e)
        let result = layout.inserting(other, beside: c, axis: .horizontal)
        #expect(result.leaves == [a, b, c, d, e])
        let panes = result.geometry(in: bounds).panes
        // d above e, both to the right of c.
        #expect(panes[e]!.minY > panes[d]!.maxY)
        #expect(panes[d]!.minX > panes[c]!.maxX && panes[e]!.minX == panes[d]!.minX)
    }

    @Test("The other splits keep their ratios")
    func keepsRatios() {
        guard case .split(let rootID, _, _, _, _) = layout.root else { Issue.record("expected a split"); return }
        let moved = layout.settingRatio(0.3, forSplit: rootID)
        guard case .split(_, _, let ratio, _, _) = moved.inserting(PaneLayout(leaf: d), beside: b, axis: .vertical).root else {
            Issue.record("expected a split"); return
        }
        #expect(ratio == 0.3)
    }

    @Test("An unknown pane leaves the layout as it was")
    func unknown() { #expect(layout.inserting(PaneLayout(leaf: d), beside: UUID(), axis: .horizontal) == layout) }
}

@Suite("Splitting a pane on any side")
struct SplitSideTests {
    private let a = UUID(), b = UUID()
    private let bounds = CGRect(x: 0, y: 0, width: 1006, height: 606)

    @Test("Left and above put the new pane first; right and below put it after")
    func sides() {
        let layout = PaneLayout(leaf: a)
        let right = layout.splitting(a, axis: .horizontal, with: b)
        let left = layout.splitting(a, axis: .horizontal, with: b, before: true)
        let below = layout.splitting(a, axis: .vertical, with: b)
        let above = layout.splitting(a, axis: .vertical, with: b, before: true)

        #expect(right.geometry(in: bounds).panes[b]!.minX > right.geometry(in: bounds).panes[a]!.minX)
        #expect(left.geometry(in: bounds).panes[b]!.maxX <= left.geometry(in: bounds).panes[a]!.minX)
        #expect(below.geometry(in: bounds).panes[b]!.minY > below.geometry(in: bounds).panes[a]!.minY)
        #expect(above.geometry(in: bounds).panes[b]!.maxY <= above.geometry(in: bounds).panes[a]!.minY)
        #expect(left.leaves == [b, a] && above.leaves == [b, a])
    }

    @Test("Splitting one pane of several to the left leaves the others where they were")
    func insideALayout() {
        let c = UUID()
        let layout = PaneLayout(leaf: a).splitting(a, axis: .horizontal, with: c)
        let result = layout.splitting(c, axis: .horizontal, with: b, before: true)
        #expect(result.leaves == [a, b, c])
    }
}

@Suite("Tab names")
struct TabNameTests {
    @Test("A name is trimmed and kept on one line")
    func trimming() {
        #expect(TabName.normalised("  prod db  ") == "prod db")
        #expect(TabName.normalised("a\nb") == "a b")
    }

    @Test("An empty name means the automatic title")
    func empty() {
        #expect(TabName.normalised("") == nil)
        #expect(TabName.normalised("  \n ") == nil)
    }

    @Test("A very long name is shortened")
    func long() {
        let name = TabName.normalised(String(repeating: "x", count: 200))
        #expect(name?.count == TabName.maximumLength)
    }
}

@Suite("Naming a copy")
struct CopyNameTests {
    @Test("A copy says so")
    func first() { #expect(CopyName.of("web", among: ["web"]) == "web copy") }

    @Test("A second copy is numbered")
    func numbered() {
        #expect(CopyName.of("web", among: ["web", "web copy"]) == "web copy 2")
        #expect(CopyName.of("web", among: ["web", "web copy", "web copy 2"]) == "web copy 3")
    }

    @Test("Copying a copy does not stack the word")
    func copyOfCopy() {
        #expect(CopyName.of("web copy", among: ["web", "web copy"]) == "web copy 2")
        #expect(CopyName.of("web copy 2", among: ["web", "web copy", "web copy 2"]) == "web copy 3")
    }

    @Test("Names are compared without case, and blank names still get one")
    func casing() {
        #expect(CopyName.of("Web", among: ["WEB COPY"]) == "Web copy 2")
        #expect(CopyName.of("  ", among: []) == "Host copy")
    }
}

@Suite("Host trust")
struct HostTrustTests {
    private func key(_ fp: String, revoked: Bool = false, age: Double = 0) -> HostTrust.Key {
        .init(keyType: "ssh-ed25519", fingerprintSHA256: fp, addedAt: Date(timeIntervalSince1970: 1_000 - age), source: .tofu, revoked: revoked)
    }

    @Test("No stored key means not trusted yet")
    func unknown() { #expect(HostTrust.status(of: []) == .unknown) }

    @Test("A stored key means trusted, newest first")
    func trusted() {
        let status = HostTrust.status(of: [key("old", age: 100), key("new")])
        #expect(status.isTrusted)
        guard case .trusted(let keys) = status else { Issue.record("expected trusted"); return }
        #expect(keys.map(\.fingerprintSHA256) == ["new", "old"])
    }

    @Test("Only revoked keys means refused")
    func revoked() {
        let status = HostTrust.status(of: [key("a", revoked: true)])
        #expect(status == .revoked([key("a", revoked: true)]))
        #expect(!status.isTrusted)
    }

    @Test("A revoked key beside a trusted one does not make the host untrusted, and is not listed")
    func mixed() {
        guard case .trusted(let keys) = HostTrust.status(of: [key("gone", revoked: true), key("ok")]) else {
            Issue.record("expected trusted"); return
        }
        #expect(keys.map(\.fingerprintSHA256) == ["ok"])
    }
}

@Suite("Remembering collapsed folders")
struct CollapsedFoldersTests {
    @Test("What is saved is read back")
    func roundTrip() {
        let ids: Set<UUID> = [UUID(), UUID(), UUID()]
        #expect(CollapsedFolders.decode(CollapsedFolders.encode(ids)) == ids)
        #expect(CollapsedFolders.decode(CollapsedFolders.encode([])) == [])
    }

    @Test("The saved text is stable, whatever order the set is in")
    func stable() {
        let a = UUID(), b = UUID()
        #expect(CollapsedFolders.encode([a, b]) == CollapsedFolders.encode([b, a]))
    }

    @Test("Damaged or empty text means nothing is collapsed, and good entries survive")
    func damaged() {
        let good = UUID()
        #expect(CollapsedFolders.decode("") == [])
        #expect(CollapsedFolders.decode("not a uuid") == [])
        #expect(CollapsedFolders.decode("junk, \(good.uuidString) ,more") == [good])
    }

    @Test("Deleted folders are forgotten, but nothing is dropped while no folders are known")
    func pruning() {
        let kept = UUID(), gone = UUID()
        #expect(CollapsedFolders.pruned([kept, gone], keeping: [kept]) == [kept])
        #expect(CollapsedFolders.pruned([kept, gone], keeping: []) == [kept, gone])
    }
}

@Suite("Checking a port forward")
struct ForwardCheckTests {
    private func check(_ kind: ForwardKind, _ address: String = "127.0.0.1", _ port: Int = 8080, _ host: String = "db", _ dport: Int = 5432) -> String? {
        ForwardCheck.problem(kind: kind, bindAddress: address, bindPort: port, destinationHost: host, destinationPort: dport)
    }

    @Test("A complete forward is fine")
    func fine() {
        #expect(check(.local) == nil)
        #expect(check(.remote) == nil)
        #expect(check(.dynamic, "127.0.0.1", 1080, "", 0) == nil)
    }

    @Test("A local forward needs a real port; a remote one may leave it to the server")
    func ports() {
        #expect(check(.local, "127.0.0.1", 0) != nil)
        #expect(check(.remote, "127.0.0.1", 0) == nil)
        #expect(check(.local, "127.0.0.1", 70_000) != nil)
        #expect(check(.remote, "127.0.0.1", -1) != nil)
    }

    @Test("Where it listens and where it goes are required, except for a SOCKS proxy")
    func required() {
        #expect(check(.local, "  ") != nil)
        #expect(check(.local, "127.0.0.1", 8080, " ") != nil)
        #expect(check(.remote, "127.0.0.1", 8080, "localhost", 0) != nil)
        #expect(check(.dynamic, "127.0.0.1", 1080, "", 0) == nil)
    }

    @Test("Listening beyond the machine itself is cautioned, in the right words for each kind")
    func caution() {
        #expect(ForwardCheck.caution(kind: .local, bindAddress: "127.0.0.1") == nil)
        #expect(ForwardCheck.caution(kind: .remote, bindAddress: "localhost") == nil)
        #expect(ForwardCheck.caution(kind: .local, bindAddress: "0.0.0.0")?.contains("Anyone") == true)
        #expect(ForwardCheck.caution(kind: .remote, bindAddress: "0.0.0.0")?.contains("GatewayPorts") == true)
    }

    @Test("The explanation says which end listens")
    func explanation() {
        let local = ForwardCheck.explanation(kind: .local, bindAddress: "127.0.0.1", bindPort: 8080, destinationHost: "db", destinationPort: 5432)
        let remote = ForwardCheck.explanation(kind: .remote, bindAddress: "127.0.0.1", bindPort: 0, destinationHost: "localhost", destinationPort: 3000)
        #expect(local.contains("on this Mac") && local.contains("db:5432"))
        #expect(remote.contains("server listen") && remote.contains("chooses") && remote.contains("localhost:3000"))
    }
}

@Suite("Keeping a session's forwards in step")
struct ForwardSyncTests {
    private func item(_ id: UUID, on: Bool = true, auto: Bool = false) -> ForwardSync.Item { .init(id: id, isEnabled: on, autoStart: auto) }

    @Test("Switching a running forward off stops it")
    func switchOff() {
        let a = UUID()
        let result = ForwardSync.changes(old: [item(a)], new: [item(a, on: false)], running: [a], isSessionLive: true)
        #expect(result.stop == [a] && result.start.isEmpty)
    }

    @Test("Deleting a running forward stops it")
    func deleted() {
        let a = UUID()
        #expect(ForwardSync.changes(old: [item(a)], new: [], running: [a], isSessionLive: true).stop == [a])
    }

    @Test("Switching an automatic forward on starts it; a manual one waits for the user")
    func switchOn() {
        let auto = UUID(), manual = UUID()
        let result = ForwardSync.changes(
            old: [item(auto, on: false, auto: true), item(manual, on: false)],
            new: [item(auto, on: true, auto: true), item(manual, on: true)], running: [], isSessionLive: true
        )
        #expect(result.start == [auto] && result.stop.isEmpty)
    }

    @Test("A forward the user stopped by hand is not restarted by an unrelated edit")
    func stoppedByHandStaysStopped() {
        let a = UUID()
        let result = ForwardSync.changes(old: [item(a, auto: true)], new: [item(a, auto: true)], running: [], isSessionLive: true)
        #expect(result.start.isEmpty && result.stop.isEmpty)
    }

    @Test("A newly added automatic forward starts")
    func added() {
        let a = UUID()
        #expect(ForwardSync.changes(old: [], new: [item(a, auto: true)], running: [], isSessionLive: true).start == [a])
    }

    @Test("Nothing starts while the session is not up, but running ones are still dropped")
    func notLive() {
        let a = UUID(), b = UUID()
        let result = ForwardSync.changes(old: [], new: [item(a, auto: true)], running: [b], isSessionLive: false)
        #expect(result.start.isEmpty && result.stop == [b])
    }

    @Test("A forward that is already running is left running")
    func alreadyRunning() {
        let a = UUID()
        let result = ForwardSync.changes(old: [item(a, on: false, auto: true)], new: [item(a, auto: true)], running: [a], isSessionLive: true)
        #expect(result.start.isEmpty && result.stop.isEmpty)
    }
}
