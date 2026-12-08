import Testing
import SwiftData
@testable import CerberusModels

@MainActor
@Suite("Group colours")
struct NodeColorTests {
    private func context() throws -> ModelContext { ModelContext(try CerberusSchema.localContainer(inMemory: true)) }

    @Test("A tag names a colour; an unknown or missing tag names none")
    func tags() {
        #expect(NodeColor(tag: "red") == .red)
        #expect(NodeColor(tag: "graphite") == .graphite)
        #expect(NodeColor(tag: "chartreuse") == nil)
        #expect(NodeColor(tag: nil) == nil)
        for color in NodeColor.allCases { #expect(NodeColor(tag: color.rawValue) == color) }
    }

    @Test("A subfolder shows its parent's colour unless it has its own")
    func inheritance() throws {
        let context = try context()
        let production = TreeNode(name: "Production", colorTag: "red")
        let europe = TreeNode(name: "EU", parent: production)
        let special = TreeNode(name: "Special", colorTag: "blue", parent: production)
        let deep = TreeNode(name: "Deep", parent: europe)
        for group in [production, europe, special, deep] { context.insert(group) }
        #expect(production.effectiveColor == .red)
        #expect(europe.effectiveColor == .red)
        #expect(special.effectiveColor == .blue)
        #expect(deep.effectiveColor == .red)
        #expect(europe.ownColor == nil)
    }

    @Test("A host takes its folder's colour, and has none outside any folder")
    func hosts() throws {
        let context = try context()
        let group = TreeNode(name: "Staging", colorTag: "orange")
        let inside = SSHHost(name: "a", hostname: "a.example.com", folder: group)
        let outside = SSHHost(name: "b", hostname: "b.example.com")
        context.insert(group); context.insert(inside); context.insert(outside)
        #expect(inside.effectiveColor == .orange)
        #expect(outside.effectiveColor == nil)
    }

    @Test("A host node can have a colour of its own, which beats its folder's")
    func hostNodeOwnColour() throws {
        let context = try context()
        let folder = TreeNode(name: "Staging", colorTag: "orange")
        let host = SSHHost(name: "a", hostname: "a.example.com", folder: folder)
        context.insert(folder); context.insert(host)
        host.node?.colorTag = "teal"
        #expect(host.effectiveColor == .teal)
        host.node?.colorTag = nil
        #expect(host.effectiveColor == .orange)
    }

    @Test("An unknown colour from a newer version is ignored rather than breaking anything")
    func unknownTag() throws {
        let context = try context()
        let group = TreeNode(name: "G", colorTag: "from-the-future")
        context.insert(group)
        #expect(group.effectiveColor == nil)
    }
}
