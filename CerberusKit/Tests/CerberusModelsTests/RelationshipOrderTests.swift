import Testing
import Foundation
import SwiftData
@testable import CerberusModels

@Suite("Saving a new host into a folder")
@MainActor
struct RelationshipOrderTests {
    private func context() throws -> ModelContext { ModelContext(try CerberusSchema.localContainer(inMemory: true)) }

    @Test("Filing the host before inserting it")
    func beforeInsert() throws {
        let c = try context()
        let folder = TreeNode(name: "G")
        c.insert(folder)
        try c.save()
        let host = SSHHost(name: "h", hostname: "h")
        host.move(to: folder)
        c.insert(host)
        try c.save()
        let fetched = try #require(try c.fetch(FetchDescriptor<SSHHost>()).first)
        #expect(fetched.folder?.id == folder.id)
        #expect((folder.children ?? []).count == 1)
        #expect(try c.fetchCount(FetchDescriptor<TreeNode>()) == 2)
    }

    @Test("Filing the host after inserting it")
    func afterInsert() throws {
        let c = try context()
        let folder = TreeNode(name: "G")
        c.insert(folder)
        try c.save()
        let host = SSHHost(name: "h", hostname: "h")
        c.insert(host)
        host.move(to: folder)
        try c.save()
        let fetched = try #require(try c.fetch(FetchDescriptor<SSHHost>()).first)
        #expect(fetched.folder?.id == folder.id)
        #expect(try c.fetchCount(FetchDescriptor<TreeNode>()) == 2)
    }
}
