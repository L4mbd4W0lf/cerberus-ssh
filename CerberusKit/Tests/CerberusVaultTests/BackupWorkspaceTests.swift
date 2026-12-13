import Testing
import Foundation
import SwiftData
import CerberusModels
@testable import CerberusVault

@MainActor
@Suite("Saved workspaces in a backup", .serialized)
struct BackupWorkspaceTests {
    private func makeContext() throws -> ModelContext { ModelContext(try CerberusSchema.localContainer(inMemory: true)) }
    private func makeVault() async throws -> Vault {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        return vault
    }

    private let layout = SavedPaneLayout.split(axis: .horizontal, ratio: 0.3, first: .pane(0), second: .pane(1))

    /// Two hosts and a workspace with both, split.
    private func seeded() throws -> (context: ModelContext, web: SSHHost, db: SSHHost, workspace: SavedWorkspace) {
        let context = try makeContext()
        let web = SSHHost(name: "web", hostname: "web.example"), db = SSHHost(name: "db", hostname: "db.example")
        context.insert(web); context.insert(db)
        let workspace = SavedWorkspace(
            name: "deploy", hostIDs: [web.id, db.id], opening: .newWindowPanes, reusesOpenSessions: true,
            layout: layout, startups: [.command("htop"), nil], broadcastsOnOpen: true, sortOrder: 2
        )
        context.insert(workspace)
        try context.save()
        return (context, web, db, workspace)
    }

    @Test("Workspaces travel with everything they hold")
    func roundTrip() async throws {
        let vault = try await makeVault()
        let (source, web, db, workspace) = try seeded()
        let archive = try await BackupService.makeArchive(context: source, vault: vault, options: BackupOptions())
        #expect(archive.workspaces?.count == 1)

        let target = try makeContext()
        let result = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        #expect(result.added == 3)
        let restored = try #require(try target.fetch(FetchDescriptor<SavedWorkspace>()).first)
        #expect(restored.id == workspace.id && restored.name == "deploy" && restored.hostIDs == [web.id, db.id])
        #expect(restored.opening == .newWindowPanes && restored.reusesOpenSessions && restored.sortOrder == 2)
        #expect(restored.layout == layout)
        #expect(restored.startups == [.command("htop"), nil] && restored.broadcastsOnOpen)
        #expect(restored.createdAt.timeIntervalSince(workspace.createdAt).magnitude < 1)
    }

    @Test("A workspace's hosts follow the hosts they were matched to on this Mac")
    func hostsAreRemapped() async throws {
        let vault = try await makeVault()
        let (source, _, _, _) = try seeded()
        let archive = try await BackupService.makeArchive(context: source, vault: vault, options: BackupOptions())

        // The same server added here on its own, under another id: the restore matches it by address.
        let target = try makeContext()
        let local = SSHHost(name: "web here", hostname: "web.example")
        target.insert(local)
        try target.save()
        let preview = try BackupService.preview(archive, context: target)
        #expect(preview.workspaces.new == 1)
        try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)

        let restored = try #require(try target.fetch(FetchDescriptor<SavedWorkspace>()).first)
        let hosts = Dictionary(uniqueKeysWithValues: try target.fetch(FetchDescriptor<SSHHost>()).map { ($0.id, $0) })
        #expect(restored.hostIDs.first == local.id)
        #expect(restored.resolveHosts(hosts).map { $0?.hostname } == ["web.example", "db.example"])
        #expect(restored.layout == layout)
    }

    @Test("Merge leaves a workspace here alone; preferring the file or Replace takes the file's")
    func modes() async throws {
        let vault = try await makeVault()
        let (context, _, _, workspace) = try seeded()
        let archive = try await BackupService.makeArchive(context: context, vault: vault, options: BackupOptions())
        workspace.name = "changed here"
        try context.save()

        let preview = try BackupService.preview(archive, context: context)
        #expect(preview.workspaces.different == 1)
        try await BackupService.apply(archive, mode: .merge, context: context, vault: vault)
        #expect(workspace.name == "changed here")
        try await BackupService.apply(archive, mode: .mergePreferringImport, context: context, vault: vault)
        #expect(workspace.name == "deploy")
        #expect(try BackupService.preview(archive, context: context).workspaces.identical == 1)

        context.insert(SavedWorkspace(name: "only here"))
        try context.save()
        try await BackupService.apply(archive, mode: .replace, context: context, vault: vault)
        #expect(try context.fetch(FetchDescriptor<SavedWorkspace>()).map(\.name) == ["deploy"])
    }

    @Test("A backup made before workspaces existed has none, and restores none")
    func olderBackup() async throws {
        let archive = try BackupArchive.decode(Data(FrozenBackup.frozenJSON.utf8))
        #expect(archive.workspaces == nil)
        let context = try makeContext()
        try await BackupService.apply(archive, mode: .replace, context: context, vault: try await makeVault())
        #expect(try context.fetchCount(FetchDescriptor<SavedWorkspace>()) == 0)
    }

    @Test("With no workspaces, the file has no workspaces entry at all")
    func noneWritten() async throws {
        let context = try makeContext()
        context.insert(SSHHost(name: "h", hostname: "h.example"))
        try context.save()
        let archive = try await BackupService.makeArchive(context: context, vault: try await makeVault(), options: BackupOptions())
        #expect(archive.workspaces == nil)
        #expect(!String(decoding: try archive.encoded(), as: UTF8.self).contains("workspaces"))
    }
}
