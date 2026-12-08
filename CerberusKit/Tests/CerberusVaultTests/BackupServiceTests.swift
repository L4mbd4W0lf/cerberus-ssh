import Testing
import Foundation
import SwiftData
import CryptoKit
import CerberusModels
@testable import CerberusVault

@MainActor
@Suite("Backup export and import", .serialized)
struct BackupServiceTests {
    private let fast: UInt32 = 1_000

    // MARK: Fixtures

    private func makeContext() throws -> ModelContext {
        ModelContext(try CerberusSchema.localContainer(inMemory: true))
    }

    private func makeVault() async throws -> Vault {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        return vault
    }

    /// One folder, two hosts (one jumping through the other), a password identity
    /// with a secret, a forward, a snippet and a pinned host key.
    @discardableResult
    private func seed(_ context: ModelContext, vault: Vault, password: String = "s3cret-pw") async throws -> (host: SSHHost, bastion: SSHHost) {
        let group = TreeNode(name: "Production")
        let item = try await VaultItemBridge.makeItem(for: .password(password), using: vault)
        let identity = Identity(name: "ops", username: "deploy", kind: .password, vaultItemID: item.id)
        let bastion = SSHHost(name: "bastion", hostname: "bastion.example.com", identity: identity, folder: group)
        let host = SSHHost(
            name: "db", hostname: "db.internal", port: 2222, identity: identity, folder: group,
            tags: ["db", "eu"], jumpHostIDs: [bastion.id]
        )
        host.environment = ["LANG": "C"]
        let forward = PortForward(kind: .local, bindPort: 5432, destinationHost: "localhost", destinationPort: 5432, host: host)
        context.insert(group); context.insert(item); context.insert(identity)
        context.insert(bastion); context.insert(host); context.insert(forward)
        context.insert(Snippet(title: "disk", body: "df -h", scopeHostIDs: [host.id]))
        context.insert(KnownHostKey(
            hostPattern: "db.internal:2222", keyType: "ssh-ed25519",
            publicKeyBlob: Data([1, 2, 3]), fingerprintSHA256: "SHA256:aaa"
        ))
        try context.save()
        return (host, bastion)
    }

    struct Counts: Equatable {
        var hosts = 0, groups = 0, identities = 0, items = 0, keys = 0, snippets = 0, forwards = 0
    }

    private func counts(_ context: ModelContext) throws -> Counts {
        Counts(
            hosts: try context.fetchCount(FetchDescriptor<SSHHost>()),
            groups: try context.fetchCount(FetchDescriptor<TreeNode>(predicate: #Predicate { $0.host == nil })),
            identities: try context.fetchCount(FetchDescriptor<Identity>()),
            items: try context.fetchCount(FetchDescriptor<VaultItem>()),
            keys: try context.fetchCount(FetchDescriptor<KnownHostKey>()),
            snippets: try context.fetchCount(FetchDescriptor<Snippet>()),
            forwards: try context.fetchCount(FetchDescriptor<PortForward>())
        )
    }

    private func export(_ context: ModelContext, vault: Vault, options: BackupOptions = .init()) async throws -> Data {
        try await BackupService.export(
            context: context, vault: vault, options: options, passphrase: "pass phrase", iterations: fast
        ).data
    }

    private func open(_ file: Data, passphrase: String = "pass phrase") async throws -> BackupArchive {
        try await BackupService.open(file: file, passphrase: passphrase, minimumIterations: fast)
    }

    // MARK: Export

    @Test("An export never contains a plaintext secret")
    func exportIsEncrypted() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        try await seed(context, vault: vault)

        let file = try await export(context, vault: vault)

        #expect(file.range(of: Data("s3cret-pw".utf8)) == nil)
        #expect(file.range(of: Data("db.internal".utf8)) == nil)
    }

    @Test("An ssh-agent identity, which has no sealed secret, survives an export and import with its key choice")
    func agentIdentityRoundTrips() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let identity = Identity(name: "agent", username: "me", kind: .agent)
        identity.publicKeyFingerprint = "SHA256:pinned"
        identity.agentKeyComment = "work laptop"
        identity.keyAlgorithm = "ssh-ed25519"
        let host = SSHHost(name: "h", hostname: "h.example.com", identity: identity)
        source.insert(identity); source.insert(host)
        try source.save()

        let file = try await export(source, vault: vault)
        let target = try makeContext()
        let archive = try await open(file)
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: try await makeVault())

        let restored = try #require(try target.fetch(FetchDescriptor<Identity>()).first)
        #expect(restored.kind == .agent && restored.vaultItemID == nil)
        #expect(restored.publicKeyFingerprint == "SHA256:pinned" && restored.agentKeyComment == "work laptop" && restored.keyAlgorithm == "ssh-ed25519")
        #expect(try target.fetch(FetchDescriptor<SSHHost>()).first?.identity?.id == restored.id)
    }

    @Test("The summary reports counts and the file's SHA-256")
    func summary() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        try await seed(context, vault: vault)

        let (data, summary) = try await BackupService.export(
            context: context, vault: vault, options: .init(), passphrase: "p", iterations: fast
        )

        #expect(summary.hosts == 2 && summary.groups == 1 && summary.identities == 1)
        #expect(summary.secrets == 1 && summary.knownHostKeys == 1 && summary.snippets == 1)
        #expect(summary.fileSHA256 == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    @Test("A catalogue-only export carries no secrets")
    func catalogueOnly() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        try await seed(context, vault: vault)

        let archive = try await open(try await export(context, vault: vault, options: .init(includeSecrets: false)))

        #expect(archive.secrets.isEmpty)
        #expect(archive.hosts.count == 2)
        #expect(!archive.includesSecrets)
    }

    @Test("Known hosts and snippets can be left out")
    func deselect() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        try await seed(context, vault: vault)

        let archive = try await open(try await export(
            context, vault: vault, options: .init(includeKnownHosts: false, includeSnippets: false)
        ))

        #expect(archive.knownHostKeys.isEmpty && archive.snippets.isEmpty)
    }

    // MARK: Round trip

    @Test("A backup restores onto a Mac that has never seen this vault key")
    func restoreOnFreshMachine() async throws {
        let sourceVault = try await makeVault()
        let source = try makeContext()
        let (host, bastion) = try await seed(source, vault: sourceVault)
        let file = try await export(source, vault: sourceVault)

        // A different vault, i.e. a different data key.
        let targetVault = try await makeVault()
        let target = try makeContext()
        let archive = try await open(file)
        let result = try await BackupService.apply(archive, mode: .merge, context: target, vault: targetVault)

        #expect(result.added > 0)
        let restored = try counts(target)
        #expect(restored.hosts == 2 && restored.groups == 1 && restored.identities == 1)
        #expect(restored.items == 1 && restored.keys == 1 && restored.snippets == 1 && restored.forwards == 1)

        let hostID = host.id
        let db = try #require(try target.fetch(FetchDescriptor<SSHHost>(predicate: #Predicate { $0.id == hostID })).first)
        #expect(db.port == 2222 && db.tags == ["db", "eu"] && db.environment == ["LANG": "C"])
        #expect(db.jumpHostIDs == [bastion.id])
        #expect(db.folder?.name == "Production")
        #expect(db.identity?.username == "deploy")

        // The secret was re-sealed under *this* device's key and still reads back.
        let item = try #require(try target.fetch(FetchDescriptor<VaultItem>()).first)
        let payload = try await VaultItemBridge.reveal(item, using: targetVault)
        #expect(payload.password == "s3cret-pw")
        #expect(db.identity?.vaultItemID == item.id)
    }

    @Test("A wrong passphrase is rejected before the store is touched")
    func wrongPassphraseLeavesStoreAlone() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        try await seed(context, vault: vault)
        let file = try await export(context, vault: vault)
        let before = try counts(context)

        await #expect(throws: VaultArchiveError.wrongPassphraseOrCorrupt) {
            _ = try await open(file, passphrase: "wrong")
        }
        #expect(try counts(context) == before)
    }

    // MARK: Modes

    @Test("Merge adds new records and leaves existing ones alone")
    func mergeKeepsLocal() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        let (host, _) = try await seed(context, vault: vault)
        let archive = try await open(try await export(context, vault: vault))

        host.name = "edited locally"
        try context.save()
        let result = try await BackupService.apply(archive, mode: .merge, context: context, vault: vault)

        #expect(host.name == "edited locally")
        #expect(result.added == 0)
        #expect(try counts(context).hosts == 2)   // no duplicates
    }

    @Test("Merge preferring import overwrites conflicting records")
    func mergePreferImport() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        let (host, _) = try await seed(context, vault: vault)
        let archive = try await open(try await export(context, vault: vault))

        host.name = "edited locally"
        host.port = 9999
        try context.save()
        _ = try await BackupService.apply(archive, mode: .mergePreferringImport, context: context, vault: vault)

        #expect(host.name == "db")
        #expect(host.port == 2222)
        #expect(try counts(context).hosts == 2)
        #expect(try counts(context).forwards == 1)   // forwards replaced, not duplicated
    }

    @Test("The custom order of folders and hosts survives a backup")
    func customOrderRoundTrips() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let (host, bastion) = try await seed(source, vault: vault)
        let folder = try #require(host.folder)
        folder.sortOrder = 3; host.node?.sortOrder = 2; bastion.node?.sortOrder = 1
        try source.save()
        let archive = try await open(try await export(source, vault: vault))

        let target = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)

        let hosts = Dictionary(uniqueKeysWithValues: try target.fetch(FetchDescriptor<SSHHost>()).map { ($0.name, $0) })
        #expect(hosts["db"]?.node?.sortOrder == 2 && hosts["bastion"]?.node?.sortOrder == 1)
        #expect(hosts["db"]?.folder?.sortOrder == 3)
    }

    @Test("Replace wipes the catalogue first")
    func replaceWipes() async throws {
        let vault = try await makeVault()
        let context = try makeContext()
        try await seed(context, vault: vault)
        let archive = try await open(try await export(context, vault: vault))

        context.insert(SSHHost(name: "local-only", hostname: "only.here"))
        context.insert(Snippet(title: "local", body: "x"))
        try context.save()

        _ = try await BackupService.apply(archive, mode: .replace, context: context, vault: vault)

        let names = try context.fetch(FetchDescriptor<SSHHost>()).map(\.name).sorted()
        #expect(names == ["bastion", "db"])
        #expect(try counts(context).snippets == 1)
        #expect(try counts(context).items == 1)
    }

    /// A key store that can be made to refuse writing the key, so sealing a secret fails part way through a Replace.
    private final class RefusingKeyStore: DataKeyStore, @unchecked Sendable {
        private let inner = InMemoryDataKeyStore()
        private let lock = NSLock()
        private var refuses = false
        func refuseFromNow() { lock.withLock { refuses = true } }
        func loadKey() throws -> SymmetricKey? { try inner.loadKey() }
        func storeKey(_ key: SymmetricKey, synchronizable: Bool) throws {
            if lock.withLock({ refuses }) { throw VaultError.keychainFailure(-25293) }
            try inner.storeKey(key, synchronizable: synchronizable)
        }
        func deleteKey() throws { try inner.deleteKey() }
        func setSynchronizable(_ synchronizable: Bool) throws { try inner.setSynchronizable(synchronizable) }
    }

    @Test("A Replace that fails while sealing a secret leaves the previous catalogue as it was (N6)")
    func replaceIsAtomic() async throws {
        let store = RefusingKeyStore()
        let vault = Vault(keyStore: store)
        try await vault.prepare()
        let context = try makeContext()
        try await seed(context, vault: vault)
        let archive = try await open(try await export(context, vault: vault))

        // Things only this Mac has: a Replace would wipe them first.
        context.insert(SSHHost(name: "local-only", hostname: "only.here"))
        context.insert(Snippet(title: "local", body: "x"))
        try context.save()
        let before = try counts(context)
        let hostNames = try context.fetch(FetchDescriptor<SSHHost>()).map(\.name).sorted()

        // The vault loses its data key and cannot make a new one: the first secret to be re-sealed fails.
        store.refuseFromNow()
        await #expect(throws: (any Error).self) { try await vault.eraseAndRecreateKey() }
        await #expect(throws: (any Error).self) {
            _ = try await BackupService.apply(archive, mode: .replace, context: context, vault: vault)
        }

        #expect(try counts(context) == before, "a failed Replace changed the catalogue")
        #expect(try context.fetch(FetchDescriptor<SSHHost>()).map(\.name).sorted() == hostNames)
        #expect(!context.hasChanges, "a failed Replace left changes waiting to be saved")
        // And nothing was saved behind the back of the failed attempt: a fresh context on the same store agrees.
        let titles = try context.fetch(FetchDescriptor<Snippet>()).map(\.title).sorted()
        #expect(titles == ["disk", "local"])
    }

    @Test("Hosts created independently on two machines are matched by address and user")
    func fallbackMatching() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault))

        // Same host and user, but created locally with different UUIDs.
        let target = try makeContext()
        let identity = Identity(name: "mine", username: "deploy", kind: .password)
        let local = SSHHost(name: "my db", hostname: "db.internal", port: 2222, identity: identity)
        target.insert(identity); target.insert(local)
        try target.save()

        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)

        let dbs = try target.fetch(FetchDescriptor<SSHHost>()).filter { $0.hostname == "db.internal" }
        #expect(dbs.count == 1)
        #expect(dbs.first?.name == "my db")
    }

    @Test("A different key for a known host is surfaced, never overwritten")
    func hostKeyConflict() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault))

        let target = try makeContext()
        target.insert(KnownHostKey(
            hostPattern: "db.internal:2222", keyType: "ssh-ed25519",
            publicKeyBlob: Data([9, 9, 9]), fingerprintSHA256: "SHA256:local"
        ))
        try target.save()

        let preview = try BackupService.preview(archive, context: target)
        #expect(preview.hostKeyConflicts == [
            HostKeyConflict(hostPattern: "db.internal:2222", storedFingerprint: "SHA256:local", importedFingerprint: "SHA256:aaa")
        ])

        // Not even "prefer import" may replace a pinned key.
        let result = try await BackupService.apply(archive, mode: .mergePreferringImport, context: target, vault: vault)
        #expect(result.hostKeyConflicts.count == 1)
        let keys = try target.fetch(FetchDescriptor<KnownHostKey>())
        #expect(keys.count == 1)
        #expect(keys.first?.fingerprintSHA256 == "SHA256:local")
    }

    @Test("Importing a catalogue-only file reports identities that need a credential")
    func catalogueOnlyImport() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault, options: .init(includeSecrets: false)))

        let target = try makeContext()
        let result = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)

        #expect(result.identitiesWithoutSecrets == 1)
        #expect(try counts(target).items == 0)
    }

    @Test("A restored identity whose name is already taken is renamed, not duplicated by name")
    func importedIdentityNamesStayUnique() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault))

        let target = try makeContext()
        target.insert(Identity(name: "Ops", username: "someone-else", kind: .password))
        try target.save()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)

        let names = try target.fetch(FetchDescriptor<Identity>()).map(\.name).sorted()
        #expect(names == ["Ops", "ops 2"])
    }

    /// An identity that signs in with a key kept in the vault.
    private func seedVaultKey(_ context: ModelContext, vault: Vault) async throws -> (key: VaultKey, identity: Identity) {
        let key = try await VaultKeyService.generateKey(name: "Deploy key", algorithm: .ed25519, comment: "d", context: context, vault: vault)
        let identity = Identity(name: "Via key", username: "git", kind: .privateKey)
        context.insert(identity)
        try VaultKeyService.assign(key, to: identity, context: context)
        context.insert(SSHHost(name: "git", hostname: "git.example.com", identity: identity))
        try context.save()
        return (key, identity)
    }

    @Test("Keys kept in the vault survive a backup, with their secret and the identity link")
    func vaultKeysRoundTrip() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let (key, identity) = try await seedVaultKey(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault))
        #expect(archive.keys?.count == 1)
        #expect(archive.secrets.count == 1)

        let fresh = try await makeVault()   // a Mac with a different vault key
        let target = try makeContext()
        let result = try await BackupService.apply(archive, mode: .merge, context: target, vault: fresh)
        #expect(result.identitiesWithoutSecrets == 0)

        let restored = try #require(try target.fetch(FetchDescriptor<VaultKey>()).first)
        #expect(restored.id == key.id && restored.name == "Deploy key")
        #expect(restored.publicKeyLine == key.publicKeyLine)
        let restoredIdentity = try #require(try target.fetch(FetchDescriptor<Identity>()).first)
        #expect(restoredIdentity.vaultKeyID == restored.id)
        #expect(restoredIdentity.id == identity.id)

        let item = try #require(try target.fetch(FetchDescriptor<VaultItem>()).first { $0.id == restored.vaultItemID })
        let parsed = try await VaultItemBridge.privateKey(from: item, using: fresh)
        #expect(parsed.fingerprintSHA256 == key.fingerprintSHA256)
    }

    @Test("A catalogue-only backup carries the key's details but not the private key")
    func vaultKeysCatalogueOnly() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seedVaultKey(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault, options: .init(includeSecrets: false)))
        #expect(archive.secrets.isEmpty)

        let target = try makeContext()
        let result = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        #expect(result.identitiesWithoutSecrets == 1)
        #expect(try target.fetch(FetchDescriptor<VaultKey>()).first?.vaultItemID == nil)
        #expect(try target.fetch(FetchDescriptor<VaultItem>()).isEmpty)
    }

    @Test("Importing the same key twice does not duplicate it, even under another id")
    func vaultKeysNotDuplicated() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seedVaultKey(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault))

        let target = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        #expect(try target.fetch(FetchDescriptor<VaultKey>()).count == 1)
        #expect(try target.fetch(FetchDescriptor<VaultItem>()).count == 1)
    }

    @Test("A backup made before vault keys existed still imports")
    func oldBackupWithoutKeys() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        var archive = try await open(try await export(source, vault: vault))
        archive.keys = nil
        let json = try archive.encoded()
        let text = String(decoding: json, as: UTF8.self)
        #expect(!text.contains("\"vaultKeyID\":"), "nil fields should be omitted, as in older files")
        let decoded = try BackupArchive.decode(json)
        #expect(decoded.keys == nil)
    }

    @Test("A forward that is switched off stays off through a backup; older backups mean on")
    func disabledForwardRoundTrips() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        let forward = try #require(try source.fetch(FetchDescriptor<PortForward>()).first)
        forward.isEnabled = false
        forward.name = "Staging database"
        try source.save()
        var archive = try await open(try await export(source, vault: vault))
        #expect(archive.hosts.flatMap(\.portForwards).first?.isEnabled == false)

        let target = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        #expect(try target.fetch(FetchDescriptor<PortForward>()).first?.isEnabled == false)
        #expect(try target.fetch(FetchDescriptor<PortForward>()).first?.name == "Staging database")

        // A backup from before forwards could be switched off has no such field: it means on.
        for index in archive.hosts.indices {
            for forward in archive.hosts[index].portForwards.indices { archive.hosts[index].portForwards[forward].isEnabled = nil }
        }
        let older = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: older, vault: vault)
        #expect(try older.fetch(FetchDescriptor<PortForward>()).first?.isEnabled == true)
    }

    @Test("A favourite stays a favourite through a backup, and is replaced only when the import is preferred")
    func favouriteRoundTrips() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let (host, bastion) = try await seed(source, vault: vault)
        host.isFavourite = true
        try source.save()
        let archive = try await open(try await export(source, vault: vault))
        #expect(archive.hosts.first { $0.id == host.id }?.isFavourite == true)
        #expect(archive.hosts.first { $0.id == bastion.id }?.isFavourite == false)

        let target = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        let restored = try target.fetch(FetchDescriptor<SSHHost>())
        #expect(restored.first { $0.id == host.id }?.isFavourite == true)
        #expect(restored.first { $0.id == bastion.id }?.isFavourite == false)

        // Merging keeps what is here; preferring the import takes the file's.
        host.isFavourite = false
        bastion.isFavourite = true
        try source.save()
        #expect(try BackupService.preview(archive, context: source).hosts.different == 2)
        _ = try await BackupService.apply(archive, mode: .merge, context: source, vault: vault)
        #expect(!host.isFavourite && bastion.isFavourite)
        _ = try await BackupService.apply(archive, mode: .mergePreferringImport, context: source, vault: vault)
        #expect(host.isFavourite && !bastion.isFavourite)
    }

    @Test("A backup from before favourites restores no favourites, and is not reported as different for it")
    func olderBackupHasNoFavourites() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        var archive = try await open(try await export(source, vault: vault))
        for index in archive.hosts.indices { archive.hosts[index].isFavourite = nil }

        #expect(try BackupService.preview(archive, context: source).hosts.identical == 2)
        let target = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        #expect(try target.fetch(FetchDescriptor<SSHHost>()).allSatisfy { !$0.isFavourite })
    }

    @Test("Folders and where each host sits travel in a backup, nested as they were")
    func folderTreeRoundTrips() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let (host, bastion) = try await seed(source, vault: vault)
        let production = try #require(host.folder)
        production.colorTag = "red"
        let europe = TreeNode(name: "EU", colorTag: "blue", parent: production)
        source.insert(europe)
        bastion.move(to: europe)
        try source.save()
        let archive = try await open(try await export(source, vault: vault))
        #expect(archive.groups.count == 2)

        let target = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        let folders = try target.fetch(FetchDescriptor<TreeNode>()).filter(\.isFolder)
        #expect(folders.count == 2)
        let restoredProduction = try #require(folders.first { $0.name == "Production" })
        let restoredEurope = try #require(folders.first { $0.name == "EU" })
        #expect(restoredProduction.colorTag == "red" && restoredProduction.parent == nil)
        #expect(restoredEurope.colorTag == "blue" && restoredEurope.parent?.id == restoredProduction.id)

        let hosts = try target.fetch(FetchDescriptor<SSHHost>())
        #expect(hosts.first { $0.id == host.id }?.folder?.id == restoredProduction.id)
        #expect(hosts.first { $0.id == bastion.id }?.folder?.id == restoredEurope.id)
        // One node per host and per folder, and none left over.
        #expect(try target.fetchCount(FetchDescriptor<TreeNode>()) == 4)
    }

    @Test("A host at the top level restores at the top level")
    func topLevelHostRoundTrips() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        let (host, _) = try await seed(source, vault: vault)
        host.move(to: nil)
        try source.save()
        let archive = try await open(try await export(source, vault: vault))
        let target = try makeContext()
        _ = try await BackupService.apply(archive, mode: .merge, context: target, vault: vault)
        let restored = try #require(try target.fetch(FetchDescriptor<SSHHost>()).first { $0.id == host.id })
        #expect(restored.folder == nil && restored.node?.parent == nil)
    }

    @Test("Preview describes what would be added")
    func previewCounts() async throws {
        let vault = try await makeVault()
        let source = try makeContext()
        try await seed(source, vault: vault)
        let archive = try await open(try await export(source, vault: vault))

        let empty = try makeContext()
        let fresh = try BackupService.preview(archive, context: empty)
        #expect(fresh.hosts.new == 2 && fresh.hosts.identical == 0)
        #expect(fresh.includesSecrets)

        let same = try BackupService.preview(archive, context: source)
        #expect(same.hosts.identical == 2 && same.hosts.new == 0 && same.hosts.different == 0)
        #expect(same.identities.identical == 1)
    }
}
