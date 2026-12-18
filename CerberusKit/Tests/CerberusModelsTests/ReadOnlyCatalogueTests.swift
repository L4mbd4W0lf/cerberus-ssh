import Testing
import Foundation
import SwiftData
@testable import CerberusModels

@MainActor
@Suite("Reading the catalogue without touching it")
struct ReadOnlyCatalogueTests {
    private let dir: URL
    private let store: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cerberus-read-only-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = dir.appendingPathComponent("CerberusSSH.store")
    }

    /// The catalogue as the app has it open: a container on the store, with these hosts saved.
    private func liveCatalogue(hosts: [String]) throws -> ModelContainer {
        let container = try CerberusSchema.localContainer(at: store, backupFolder: dir.appendingPathComponent("Migration Backups"))
        let context = ModelContext(container)
        for name in hosts { context.insert(SSHHost(name: name, hostname: "\(name).example.test")) }
        try context.save()
        return container
    }

    private func hostNames(in catalogue: ReadOnlyCatalogue) throws -> [String] {
        try ModelContext(catalogue.container).fetch(FetchDescriptor<SSHHost>()).map(\.name).sorted()
    }

    /// The live files, byte for byte (the shared-memory index is SQLite's own and may change on a read).
    private func liveFiles() throws -> [String: Data] {
        var files: [String: Data] = [:]
        for suffix in ["", "-wal"] where FileManager.default.fileExists(atPath: store.path + suffix) {
            files[suffix] = try Data(contentsOf: URL(fileURLWithPath: store.path + suffix))
        }
        return files
    }

    @Test("There is nothing to read before there is a catalogue")
    func missing() {
        #expect(throws: ReadOnlyCatalogue.OpenError.missing) { try ReadOnlyCatalogue(storeURL: store) }
    }

    @Test("It reads what the app has saved, while the app has it open, and leaves the live files as they were")
    func readsTheLiveCatalogue() throws {
        let live = try liveCatalogue(hosts: ["web-1", "db-1"])
        let before = try liveFiles()
        let catalogue = try ReadOnlyCatalogue(storeURL: store)
        #expect(try hostNames(in: catalogue) == ["db-1", "web-1"])
        #expect(try liveFiles() == before, "reading the catalogue changed its files")

        // The app saves again while the picture is open: the picture stays as it was, and a new one sees it.
        let context = ModelContext(live)
        context.insert(SSHHost(name: "cache-1"))
        try context.save()
        #expect(try hostNames(in: catalogue) == ["db-1", "web-1"])
        #expect(try hostNames(in: ReadOnlyCatalogue(storeURL: store)) == ["cache-1", "db-1", "web-1"])
    }

    @Test("Nothing read can be saved back")
    func cannotSave() throws {
        _ = try liveCatalogue(hosts: ["web-1"])
        let catalogue = try ReadOnlyCatalogue(storeURL: store)
        let context = ModelContext(catalogue.container)
        context.insert(SSHHost(name: "sneaked-in"))
        try? context.save()
        #expect(try ModelContext(try CerberusSchema.localContainer(at: store, backupFolder: dir)).fetch(FetchDescriptor<SSHHost>()).map(\.name) == ["web-1"])
    }

    @Test("The picture is removed when it is closed, and when it goes away")
    func removedWhenClosed() throws {
        _ = try liveCatalogue(hosts: ["web-1"])
        let catalogue = try ReadOnlyCatalogue(storeURL: store)
        let folder = catalogue.folder
        #expect(FileManager.default.fileExists(atPath: folder.path))
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        #expect(mode == 0o700, "the picture of the catalogue is readable by others")
        catalogue.close()
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        var other: ReadOnlyCatalogue? = try ReadOnlyCatalogue(storeURL: store)
        let otherFolder = try #require(other?.folder)
        other = nil
        #expect(!FileManager.default.fileExists(atPath: otherFolder.path))
    }

    @Test("A catalogue from an older version is left for the app to migrate: not opened, not migrated, not copied aside")
    func olderIsNotMigrated() throws {
        let schema = Schema(versionedSchema: CerberusSchemaV4.self)
        do {
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: store, cloudKitDatabase: .none))
            let context = ModelContext(container)
            context.insert(CerberusSchemaV4.SSHHost())
            try context.save()
        }
        #expect(throws: ReadOnlyCatalogue.OpenError.notCurrent(stored: "1.3.0", app: CerberusSchema.currentVersion)) {
            try ReadOnlyCatalogue(storeURL: store)
        }
        #expect(StoreBackups.storedVersion(of: store) == "1.3.0", "the catalogue was migrated")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.allSatisfy { $0.hasPrefix("CerberusSSH.store") }, "something was written beside the catalogue: \(left)")
    }
}
