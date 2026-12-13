import Testing
import Foundation
import SwiftData
import SQLite3
@testable import CerberusModels

private enum PreFavouriteMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [CerberusSchemaV1.self, CerberusSchemaV2.self] }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: CerberusSchemaV1.self, toVersion: CerberusSchemaV2.self)]
    }
}

@MainActor
@Suite("Frozen schema (v1.8.0)")
struct SchemaFreezeTests {
    /// The models as they stand. If this fails, a model changed. If it only added or dropped properties (optional
    /// or defaulted), or renamed one with `@Attribute(originalName:)`, SwiftData upgrades an old store itself: bump
    /// `CerberusSchemaCurrent.versionIdentifier` and update this text. If it changed a type or moved data between
    /// entities, it needs a migration stage first: see the notes on `CerberusSchemaCurrent`.
    static let frozen = """
AppSettings
  allowRemoteClipboardWrite: Bool
  biometricGatePolicy: String
  confirmMultilinePaste: Bool
  cursorStyleRawValue: String
  defaultTerminalType: String
  defaultThemeID: String
  fontName: String
  fontSize: Double
  id: UUID
  lastExportAt: Date?
  logMaxMegabytes: Int
  logRetentionDays: Int
  scrollbackLines: Int
  syncCatalogueEnabled: Bool
  syncVaultEnabled: Bool
Identity
  agentKeyComment: String?
  id: UUID
  keyAlgorithm: String?
  keyIsEncrypted: Bool
  kindRawValue: String
  name: String
  publicKeyFingerprint: String?
  username: String
  vaultItemID: UUID?
  vaultKeyID: UUID?
  -> hosts: SSHHost? nullify inverse=identity
KnownHostKey
  addedAt: Date
  fingerprintSHA256: String
  hostPattern: String
  id: UUID
  keyType: String
  publicKeyBlob: Data
  revoked: Bool
  sourceRawValue: String
PortForward
  autoStart: Bool
  bindAddress: String
  bindPort: Int
  destinationHost: String?
  destinationPort: Int?
  id: UUID
  isEnabled: Bool
  kindRawValue: String
  name: String?
  -> host: SSHHost? nullify inverse=portForwards
SSHHost
  agentForwarding: Bool
  autoReconnect: Bool
  compression: Bool
  connectionCount: Int
  detectedOSRawValue: String?
  detectedOSVersion: String?
  environment: Dictionary<String, String>
  hostname: String
  id: UUID
  initialCommand: String?
  isFavourite: Bool
  jumpHostIDs: Array<UUID>
  keepAliveInterval: Int
  lastConnectedAt: Date?
  loggingEnabled: Bool
  name: String
  noAuthenticationUsername: String?
  notes: String?
  port: Int
  recordInput: Bool
  tags: Array<String>
  terminalType: String
  themeID: String?
  usesNoAuthentication: Bool
  -> identity: Identity? nullify inverse=hosts
  -> node: TreeNode? cascade inverse=host
  -> portForwards: PortForward? cascade inverse=host
SavedWorkspace
  broadcastsOnOpen: Bool
  createdAt: Date
  hostIDs: Array<UUID>
  id: UUID
  layoutData: Data?
  name: String
  openingRawValue: String
  reusesOpenSessions: Bool
  sortOrder: Int
  startupData: Data?
Snippet
  body: String
  id: UUID
  scopeHostIDs: Array<UUID>
  sendNewline: Bool
  tags: Array<String>
  title: String
TreeNode
  colorTag: String?
  id: UUID
  name: String
  sortOrder: Int
  -> children: TreeNode? cascade inverse=parent
  -> host: SSHHost? nullify inverse=node
  -> parent: TreeNode? nullify inverse=children
VaultItem
  ciphertext: Data
  id: UUID
  keyVersion: Int
  nonce: Data
  updatedAt: Date
VaultKey
  algorithm: String
  createdAt: Date
  fingerprintSHA256: String
  id: UUID
  isEncrypted: Bool
  name: String
  originRawValue: String
  publicKeyLine: String
  vaultItemID: UUID?
"""

    @Test("The models are what was frozen")
    func matchesTheSnapshot() {
        let now = CerberusSchema.schemaDescription().joined(separator: "\n")
        #expect(now == Self.frozen, "A model changed. Bump the schema version and update the snapshot; if it is more than added or dropped properties, add a migration stage (see SchemaFreeze.swift).")
    }

    @Test("The schema stays CloudKit-safe: no unique constraints, optional relationships, each with an inverse")
    func cloudKitShape() {
        for line in CerberusSchema.schemaDescription() {
            #expect(!line.contains(" unique"), "unique constraint: \(line)")
            if line.hasPrefix("  ->") {
                #expect(line.contains("? "), "a relationship that is not optional: \(line)")
                #expect(!line.contains("inverse=none"), "a relationship with no inverse: \(line)")
            }
        }
    }

    @Test("The plan has the one step that needs code, from the last version with groups")
    func planIsTheOneCustomStep() {
        #expect(CerberusMigrationPlan.schemas.map { $0.versionIdentifier } == [Schema.Version(1, 3, 0), Schema.Version(1, 8, 0)])
        #expect(CerberusMigrationPlan.stages.count == 1)
    }

    @Test("A catalogue written by a newer version is refused, not quietly cut down to what this version knows")
    func newerStoreIsRefused() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("future.store")
        do {
            let schema = Schema(versionedSchema: FutureSchema.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let context = ModelContext(container)
            context.insert(SSHHost(name: "from-the-future", hostname: "future.example.com"))
            try context.save()
        }
        #expect(StoreBackups.storedVersion(of: url) == "9.9.0")
        #expect(throws: CerberusSchema.StoreError.self) {
            _ = try CerberusSchema.localContainer(at: url, backupFolder: folder.appendingPathComponent("backups"))
        }
        // Nothing was changed or copied by looking.
        #expect(StoreBackups.storedVersion(of: url) == "9.9.0")
        #expect(StoreBackups.list(in: folder.appendingPathComponent("backups")).isEmpty)
    }

    @Test("A 1.0.0 store, written with its own schema, opens through the plan with its data and no detected system")
    func v1StoreMigrates() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("v1.store")
        do {
            let schema = Schema(versionedSchema: CerberusSchemaV1.self)
            let container = try ModelContainer(for: schema,
                                               configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let context = ModelContext(container)
            let host = CerberusSchemaV1.SSHHost()
            host.name = "web-1"; host.hostname = "web1.example.com"; host.port = 2222; host.tags = ["a"]
            let group = CerberusSchemaV1.HostGroup()
            group.name = "Production"; host.group = group
            context.insert(host)
            try context.save()
        }
        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(hosts.count == 1)
        #expect(hosts.first?.name == "web-1" && hosts.first?.port == 2222 && hosts.first?.tags == ["a"])
        #expect(hosts.first?.folder?.name == "Production" && hosts.first?.node?.isHost == true)
        #expect(hosts.first?.detectedOS == nil && hosts.first?.detectedOSVersion == nil)
        #expect(hosts.first?.isFavourite == false)
    }

    @Test("A 1.1.0 store, written with its own schema, opens through the plan with its data and no favourites")
    func v2StoreMigrates() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("v2.store")
        do {
            let schema = Schema(versionedSchema: CerberusSchemaV2.self)
            let container = try ModelContainer(for: schema,
                                               configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let context = ModelContext(container)
            let host = CerberusSchemaV2.SSHHost()
            host.name = "web-1"; host.hostname = "web1.example.com"; host.port = 2222
            host.detectedOSRawValue = OperatingSystem.ubuntu.rawValue; host.detectedOSVersion = "Ubuntu 24.04.1 LTS"
            let group = CerberusSchemaV2.HostGroup()
            group.name = "Production"; host.group = group
            let forward = CerberusSchemaV2.PortForward()
            forward.bindPort = 5432; forward.host = host
            context.insert(host)
            context.insert(forward)
            try context.save()
        }
        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(hosts.count == 1)
        #expect(hosts.first?.name == "web-1" && hosts.first?.port == 2222)
        #expect(hosts.first?.folder?.name == "Production")
        #expect(hosts.first?.portForwards?.first?.bindPort == 5432)
        #expect(hosts.first?.detectedOS == .ubuntu && hosts.first?.detectedOSVersion == "Ubuntu 24.04.1 LTS")
        #expect(hosts.first?.isFavourite == false)
    }

    @Test("A 1.2.0 store, written with its own schema, opens through the plan with its data, its group now a folder")
    func v3StoreMigrates() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("v3.store")
        do {
            let schema = Schema(versionedSchema: CerberusSchemaV3.self)
            let container = try ModelContainer(for: schema,
                                               configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let context = ModelContext(container)
            let host = CerberusSchemaV3.SSHHost()
            host.name = "web-1"; host.hostname = "web1.example.com"; host.isFavourite = true
            let group = CerberusSchemaV3.HostGroup()
            group.name = "Production"; group.sortIndex = 3; host.group = group
            context.insert(host)
            try context.save()
        }
        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(hosts.count == 1)
        #expect(hosts.first?.name == "web-1" && hosts.first?.isFavourite == true)
        #expect(hosts.first?.folder?.name == "Production")
    }

    @Test("A 1.3.0 store keeps its groups as folders, with their colours and nesting, and gives every host a node under its group")
    func v4StoreMigrates() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("v4.store")
        var ids: [String: UUID] = [:]
        do {
            let schema = Schema(versionedSchema: CerberusSchemaV4.self)
            let container = try ModelContainer(for: schema,
                                               configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let context = ModelContext(container)
            let production = CerberusSchemaV4.HostGroup()
            production.name = "Production"; production.colorTag = "red"; production.sidebarOrder = 2
            let europe = CerberusSchemaV4.HostGroup()
            europe.name = "EU"; europe.parent = production
            let web = CerberusSchemaV4.SSHHost()
            web.name = "web-1"; web.hostname = "web1.example.com"; web.group = europe; web.sidebarOrder = 1; web.isFavourite = true
            let db = CerberusSchemaV4.SSHHost()
            db.name = "db-1"; db.hostname = "db1.example.com"; db.group = production
            let loose = CerberusSchemaV4.SSHHost()
            loose.name = "loose"; loose.hostname = "loose.example.com"
            let forward = CerberusSchemaV4.PortForward()
            forward.bindPort = 5432; forward.host = db
            for model in [production, europe] { context.insert(model) }
            for model in [web, db, loose] { context.insert(model) }
            context.insert(forward)
            try context.save()
            ids = ["production": production.id, "eu": europe.id, "web": web.id, "db": db.id, "loose": loose.id]
        }
        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        let nodes = try context.fetch(FetchDescriptor<TreeNode>())
        let folders = nodes.filter(\.isFolder)
        #expect(nodes.count == 5 && folders.count == 2)

        let production = try #require(folders.first { $0.name == "Production" })
        let europe = try #require(folders.first { $0.name == "EU" })
        #expect(production.id == ids["production"] && europe.id == ids["eu"])
        #expect(production.colorTag == "red" && production.parent == nil)
        #expect(europe.parent?.id == production.id)

        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        func host(_ name: String) throws -> SSHHost { try #require(hosts.first { $0.name == name }) }
        #expect(try host("web-1").folder?.id == europe.id)
        #expect(try host("web-1").isFavourite && host("web-1").id == ids["web"])
        #expect(try host("db-1").folder?.id == production.id)
        #expect(try host("db-1").portForwards?.first?.bindPort == 5432)
        #expect(try host("loose").node?.parent == nil && host("loose").node?.isHost == true)
        #expect(try host("web-1").effectiveColor == .red)
    }

    @Test("A favourite is kept")
    func favouriteIsKept() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("favourite.store")
        do {
            let context = ModelContext(try CerberusSchema.localContainer(at: url))
            let host = SSHHost(name: "db", hostname: "db.example.com")
            host.isFavourite = true
            context.insert(host)
            context.insert(SSHHost(name: "web", hostname: "web.example.com"))
            try context.save()
        }
        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        let hosts = try context.fetch(FetchDescriptor<SSHHost>(sortBy: [SortDescriptor(\.name)]))
        #expect(hosts.map(\.isFavourite) == [true, false])
    }

    @Test("A 1.2.0 store cannot be opened with the older migration plan")
    func favouriteStoreCannotDowngrade() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("newer.store")
        do {
            let context = ModelContext(try CerberusSchema.localContainer(at: url))
            let host = SSHHost(name: "web", hostname: "web.example.test")
            host.isFavourite = true
            context.insert(host)
            try context.save()
        }

        let oldSchema = Schema(versionedSchema: CerberusSchemaV2.self)
        #expect(throws: (any Error).self) {
            _ = try ModelContainer(
                for: oldSchema, migrationPlan: PreFavouriteMigrationPlan.self,
                configurations: ModelConfiguration(schema: oldSchema, url: url, cloudKitDatabase: .none)
            )
        }
        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        #expect(try context.fetch(FetchDescriptor<SSHHost>()).first?.isFavourite == true)
    }

    @Test("A detected system is kept")
    func detectedSystemIsKept() throws {
        let context = ModelContext(try CerberusSchema.localContainer(inMemory: true))
        let host = SSHHost(name: "db", hostname: "db.example.com")
        host.detectedOS = .ubuntu
        host.detectedOSVersion = "Ubuntu 24.04.1 LTS"
        context.insert(host)
        try context.save()
        let stored = try context.fetch(FetchDescriptor<SSHHost>()).first
        #expect(stored?.detectedOS == .ubuntu && stored?.detectedOSVersion == "Ubuntu 24.04.1 LTS")
    }

    // MARK: Opening stores

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cerberus-schema-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store written the way the app wrote it before the schema was versioned: a plain schema of the first
    /// release's models, no plan.
    private func writeOldStyleStore(at url: URL) throws {
        let container = try ModelContainer(
            for: Schema(CerberusSchemaV1.models),
            configurations: ModelConfiguration(url: url, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        let group = CerberusSchemaV1.HostGroup()
        group.name = "Production"
        let host = CerberusSchemaV1.SSHHost()
        host.name = "web-1"; host.hostname = "web1.example.com"; host.port = 2222; host.group = group
        host.tags = ["a", "b"]
        host.environment = ["LANG": "C"]
        let forward = CerberusSchemaV1.PortForward()
        forward.bindPort = 5432; forward.destinationHost = "db"; forward.destinationPort = 5432; forward.host = host
        context.insert(host)
        context.insert(forward)
        try context.save()
    }

    @Test("A store made before the schema was versioned opens, with its data")
    func oldStoreOpens() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("old.store")
        try writeOldStyleStore(at: url)

        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(hosts.count == 1)
        #expect(hosts.first?.name == "web-1" && hosts.first?.port == 2222)
        #expect(hosts.first?.folder?.name == "Production")
        #expect(hosts.first?.tags == ["a", "b"] && hosts.first?.environment == ["LANG": "C"])
        #expect(hosts.first?.portForwards?.count == 1)
    }

    @Test("A store written through the plan reopens")
    func newStoreReopens() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("new.store")
        do {
            let context = ModelContext(try CerberusSchema.localContainer(at: url))
            context.insert(SSHHost(name: "db", hostname: "db.example.com"))
            try context.save()
        }
        let context = ModelContext(try CerberusSchema.localContainer(at: url))
        #expect(try context.fetch(FetchDescriptor<SSHHost>()).map(\.name) == ["db"])
    }

    // MARK: The store's place

    @Test("A catalogue left in the old shared place moves to the app's own folder, with its data")
    func adoptsOurLegacyStore() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = folder.appendingPathComponent("default.store")
        let target = folder.appendingPathComponent("CerberusSSH/CerberusSSH.store")
        try writeOldStyleStore(at: legacy)

        #expect(CerberusSchema.adoptLegacyStore(from: legacy, to: target))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(FileManager.default.fileExists(atPath: target.path))
        let context = ModelContext(try CerberusSchema.localContainer(at: target))
        #expect(try context.fetch(FetchDescriptor<SSHHost>()).first?.name == "web-1")

        // And it is only ever done once.
        #expect(!CerberusSchema.adoptLegacyStore(from: legacy, to: target))
    }

    @Test("A store whose data is still in its write-ahead log is recognised as ours")
    func recognisesAStoreWithUncheckpointedData() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("default.store")
        // The container stays open, so what it saved has not been folded back into the main file.
        let container = try ModelContainer(for: Schema(CerberusSchema.allModels), configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
        let context = ModelContext(container)
        context.insert(SSHHost(name: "w", hostname: "w.example.com"))
        try context.save()
        #expect(CerberusSchema.looksLikeOurs(url))
        withExtendedLifetime(container) {}
    }

    @Test("Another app's default.store is left alone")
    func leavesForeignStore() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = folder.appendingPathComponent("default.store")
        var db: OpaquePointer?
        #expect(sqlite3_open(legacy.path, &db) == SQLITE_OK)
        sqlite3_exec(db, "CREATE TABLE ZRECIPE (Z_PK INTEGER PRIMARY KEY, ZNAME TEXT)", nil, nil, nil)
        sqlite3_close(db)

        let target = folder.appendingPathComponent("CerberusSSH/CerberusSSH.store")
        #expect(!CerberusSchema.adoptLegacyStore(from: legacy, to: target))
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test("Nothing is moved when the new store already exists")
    func keepsExistingTarget() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = folder.appendingPathComponent("default.store")
        let target = folder.appendingPathComponent("CerberusSSH.store")
        try writeOldStyleStore(at: legacy)
        try Data("x".utf8).write(to: target)
        #expect(!CerberusSchema.adoptLegacyStore(from: legacy, to: target))
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("The store has a folder of its own, not the shared default")
    func storeLocation() {
        #expect(CerberusSchema.storeURL.path.hasSuffix("/Application Support/CerberusSSH/CerberusSSH.store"))
        #expect(CerberusSchema.storeURL != CerberusSchema.legacyStoreURL)
    }
}

/// A version this build has never heard of, for the test that a newer catalogue is refused.
private enum FutureSchema: VersionedSchema {
    static let versionIdentifier = Schema.Version(9, 9, 0)
    static var models: [any PersistentModel.Type] { CerberusSchema.allModels }
}
