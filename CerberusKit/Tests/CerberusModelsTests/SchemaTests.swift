import Testing
import Foundation
import SwiftData
@testable import CerberusModels

@MainActor
@Suite("Persistence schema")
struct SchemaTests {
    private func makeContext() throws -> ModelContext {
        ModelContext(try CerberusSchema.localContainer(inMemory: true))
    }

    @Test("The whole schema loads into a container")
    func containerLoads() throws {
        _ = try makeContext()
    }

    @Test("Hosts round-trip through the store with their folder and identity")
    func hostRoundTrip() throws {
        let context = try makeContext()

        let folder = TreeNode(name: "Production")
        let identity = Identity(name: "ops", username: "ops", kind: .privateKey)
        let host = SSHHost(
            name: "web-1",
            hostname: "web1.example.com",
            port: 2222,
            identity: identity,
            folder: folder
        )
        context.insert(host)
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(fetched.count == 1)
        #expect(fetched.first?.folder?.name == "Production")
        #expect(fetched.first?.identity?.username == "ops")
        #expect(fetched.first?.hostKeyPattern == "web1.example.com:2222")
    }

    @Test("Deleting a host cascades to its port forwards")
    func cascadeDeleteForwards() throws {
        let context = try makeContext()

        let host = SSHHost(name: "db", hostname: "db.example.com")
        let forward = PortForward(kind: .local, bindPort: 5432, destinationHost: "localhost", destinationPort: 5432, host: host)
        context.insert(host)
        context.insert(forward)
        try context.save()

        context.delete(host)
        try context.save()

        #expect(try context.fetch(FetchDescriptor<PortForward>()).isEmpty)
    }

    @Test("Deleting a folder cascades to nested folders")
    func cascadeDeleteFolders() throws {
        let context = try makeContext()

        let parent = TreeNode(name: "EU")
        let child = TreeNode(name: "Ireland", parent: parent)
        context.insert(parent)
        context.insert(child)
        try context.save()

        context.delete(parent)
        try context.save()

        #expect(try context.fetch(FetchDescriptor<TreeNode>()).isEmpty)
    }

    @Test("A host has a node of its own, made with it and removed with it")
    func hostNodeLifecycle() throws {
        let context = try makeContext()
        let folder = TreeNode(name: "EU")
        let host = SSHHost(name: "web", hostname: "web.example.com", folder: folder)
        context.insert(folder); context.insert(host)
        try context.save()

        let node = try #require(host.node)
        #expect(node.isHost && !node.isFolder && node.host?.id == host.id)
        #expect(folder.isFolder && !folder.isHost)
        #expect(node.parent?.id == folder.id)
        #expect(try context.fetchCount(FetchDescriptor<TreeNode>()) == 2)

        context.delete(host)
        try context.save()
        #expect(try context.fetch(FetchDescriptor<TreeNode>()).map(\.name) == ["EU"])
        #expect((folder.children ?? []).isEmpty)
    }

    @Test("A host with no folder sits at the top level, and filing it moves its node")
    func hostMoves() throws {
        let context = try makeContext()
        let folder = TreeNode(name: "EU")
        let host = SSHHost(name: "web", hostname: "web.example.com")
        context.insert(folder); context.insert(host)
        #expect(host.folder == nil && host.node?.parent == nil)
        host.move(to: folder)
        #expect(host.folder?.id == folder.id)
        host.move(to: nil)
        #expect(host.folder == nil)
        #expect((folder.children ?? []).isEmpty)
    }

    @Test("Only a folder takes children, and never into itself or below itself")
    func movingRules() throws {
        let context = try makeContext()
        let top = TreeNode(name: "Top")
        let mid = TreeNode(name: "Mid", parent: top)
        let leaf = TreeNode(name: "Leaf", parent: mid)
        let host = SSHHost(name: "h", hostname: "h.example.com", folder: leaf)
        for node in [top, mid, leaf] { context.insert(node) }
        context.insert(host)
        let hostNode = try #require(host.node)

        #expect(!top.canMove(under: top) && !top.canMove(under: leaf))
        #expect(leaf.canMove(under: top) && leaf.canMove(under: nil))
        #expect(!leaf.canMove(under: hostNode))
        #expect(Set(top.descendants.map(\.id)) == [mid.id, leaf.id, hostNode.id])
        #expect(hostNode.descendants.isEmpty)
    }

    @Test("A host with no node is given one at the top level")
    func repairsMissingNode() throws {
        let context = try makeContext()
        let host = SSHHost(name: "h", hostname: "h.example.com")
        context.insert(host)
        if let node = host.node { context.delete(node) }
        try context.save()
        #expect(host.node == nil)
        #expect(TreeNode.repairMissingNodes(in: context) == 1)
        #expect(host.node?.parent == nil && host.node?.host?.id == host.id)
        #expect(TreeNode.repairMissingNodes(in: context) == 0)
    }

    @Test("Folder paths read from the root down")
    func folderPath() throws {
        let context = try makeContext()
        let root = TreeNode(name: "EU")
        let leaf = TreeNode(name: "Ireland", parent: root)
        let host = SSHHost(name: "h", hostname: "h.example.com", folder: leaf)
        context.insert(leaf); context.insert(host)

        #expect(leaf.pathComponents == ["EU", "Ireland"])
        #expect(host.folderPath == ["EU", "Ireland"] && host.node?.pathComponents == ["EU", "Ireland"])
    }

    @Test("A fresh install stores nothing in iCloud")
    func syncIsOffByDefault() throws {
        let settings = AppSettings()

        #expect(settings.syncCatalogueEnabled == false)
        #expect(settings.syncVaultEnabled == false)
        #expect(settings.effectiveVaultSync == false)
    }

    @Test("Vault sync cannot be on while catalogue sync is off")
    func vaultSyncRequiresCatalogueSync() {
        let settings = AppSettings()
        settings.syncVaultEnabled = true

        #expect(settings.effectiveVaultSync == false)

        settings.syncCatalogueEnabled = true
        #expect(settings.effectiveVaultSync)
    }

    @Test("Identities store a kind, not free text")
    func identityKindRoundTrip() throws {
        let context = try makeContext()
        let identity = Identity(name: "deploy", username: "deploy", kind: .privateKey)
        context.insert(identity)
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<Identity>()).first
        #expect(fetched?.kind == .privateKey)
    }

    @Test("Snippets with no scope are global")
    func snippetScope() {
        #expect(Snippet(title: "uptime", body: "uptime").isGlobal)
        #expect(!Snippet(title: "restart", body: "svc restart", scopeHostIDs: [UUID()]).isGlobal)
    }

    @Test("An identity never stores secret material directly")
    func identityHasNoSecrets() throws {
        // Guards against a regression where a password field is added to Identity:
        // credentials must live only in the sealed VaultItem.
        let mirror = Mirror(reflecting: Identity())
        let forbidden = ["password", "secret", "privateKey", "passphrase"]
        for child in mirror.children {
            let label = (child.label ?? "").lowercased()
            #expect(!forbidden.contains { label.contains($0.lowercased()) })
        }
    }
}

@MainActor
@Suite("Erasing the catalogue")
struct EraseTests {
    @Test("Batch deleting every model type leaves an empty store")
    func eraseEverything() throws {
        let context = ModelContext(try CerberusSchema.localContainer(inMemory: true))
        let folder = TreeNode(name: "g")
        let identity = Identity(name: "i", username: "u")
        let host = SSHHost(name: "h", hostname: "h.example", identity: identity, folder: folder)
        context.insert(folder); context.insert(identity); context.insert(host)
        context.insert(PortForward(bindPort: 1, host: host))
        context.insert(VaultItem()); context.insert(KnownHostKey()); context.insert(Snippet()); context.insert(AppSettings())
        try context.save()

        try context.delete(model: SSHHost.self)
        try context.delete(model: TreeNode.self)
        try context.delete(model: Identity.self)
        try context.delete(model: VaultItem.self)
        try context.delete(model: KnownHostKey.self)
        try context.delete(model: Snippet.self)
        try context.delete(model: SavedWorkspace.self)
        try context.delete(model: PortForward.self)
        try context.delete(model: AppSettings.self)
        try context.save()

        #expect(try context.fetchCount(FetchDescriptor<SSHHost>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<Identity>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<PortForward>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<KnownHostKey>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<AppSettings>()) == 0)
    }

    @Test("The store file list covers the database and its SQLite sidecars")
    func storeFiles() {
        let names = CerberusSchema.localStoreFiles().map(\.lastPathComponent)
        #expect(names.count == 3)
        #expect(names[1].hasSuffix("-shm") && names[2].hasSuffix("-wal"))
    }
}
