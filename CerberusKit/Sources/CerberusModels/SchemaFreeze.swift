import Foundation
import SwiftData
import SQLite3

/// How the persisted schema changes.
///
/// **Most changes need nothing here.** SwiftData upgrades a store by itself when the models only add or drop
/// properties, add a whole entity, or rename a property marked `@Attribute(originalName:)`: a new attribute
/// is optional or has a default (which is also what keeps it CloudKit-safe), a dropped one is ignored, and the
/// store is opened with the current models and no plan. So for those: edit the models, bump
/// ``CerberusSchemaCurrent/versionIdentifier`` (so a copy is made first, see ``StoreBackups``, and an older app
/// refuses the newer file), and update the snapshot in `SchemaFreezeTests`.
///
/// **A change SwiftData cannot make itself needs code**: a type change, or data that moves between entities, as
/// the groups becoming ``TreeNode``s did. Then keep the models as they were in a frozen version of their own
/// (`SchemaV4Models.swift` is the one to copy), add a custom stage to ``CerberusMigrationPlan`` that moves the
/// data (`TreeMigration.swift`), and a test that opens a store of the old version. Such a version can be deleted
/// once no store at it can still be out there.
///
/// Keep every change CloudKit-safe: attributes optional or defaulted, relationships optional with an inverse,
/// no unique constraints, no required relationships.
///
/// Version 1.3.0, the last with host groups (kept because the step from it is custom, see `CerberusTreeMigration`).
/// Older stores (1.0.0 to 1.2.0) differ from it only by properties SwiftData adds itself, so they are opened with
/// these models first (see ``CerberusSchema/localContainer(inMemory:at:backupFolder:)``).
public enum CerberusSchemaV4: VersionedSchema {
    public static let versionIdentifier = Schema.Version(1, 3, 0)
    /// The models that changed in 1.4.0 are kept here as they were (see `SchemaV4Models.swift`); the rest are shared.
    public static var models: [any PersistentModel.Type] {
        [HostGroup.self, SSHHost.self, Identity.self, PortForward.self,
         CerberusModels.VaultItem.self, CerberusModels.VaultKey.self, CerberusModels.KnownHostKey.self,
         CerberusModels.Snippet.self, CerberusModels.AppSettings.self]
    }
}

/// The models the app uses now. 1.4.0: the host groups are gone. Folders and hosts are both ``TreeNode``s (a host's
/// node holds the host), so what a host was filed under (`group`) is its node's parent. SwiftData cannot make that
/// change itself, so the step from 1.3.0 is custom: see `CerberusTreeMigration`. 1.5.0: ``TreeNode/sortOrder``, which
/// SwiftData adds by itself. 1.6.0: ``SSHHost/usesNoAuthentication`` and ``SSHHost/noAuthenticationUsername``, likewise.
/// 1.7.0: ``SavedWorkspace``, a new entity, which SwiftData adds by itself. 1.8.0: its ``SavedWorkspace/startupData``
/// and ``SavedWorkspace/broadcastsOnOpen``, likewise.
/// Bump the version when the models change in any way (see above).
public enum CerberusSchemaCurrent: VersionedSchema {
    public static let versionIdentifier = Schema.Version(1, 8, 0)
    public static var models: [any PersistentModel.Type] { CerberusSchema.allModels }
}

/// The one step that needs code: a store from the days of host groups (1.3.0 or older) becomes a tree of nodes.
/// Only used for such a store; every other one is opened with the current models and no plan.
public enum CerberusMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] { [CerberusSchemaV4.self, CerberusSchemaCurrent.self] }
    public static var stages: [MigrationStage] { [CerberusTreeMigration.stage] }
}

extension CerberusSchema {
    /// Where the catalogue lives: a folder of the app's own, so it is not mixed up with other
    /// unsandboxed apps' stores, which SwiftData would otherwise put beside it as `default.store`.
    public static var storeURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("CerberusSSH", isDirectory: true)
            .appendingPathComponent("CerberusSSH.store")
    }

    /// Where SwiftData put the catalogue before it had a folder of its own.
    public static var legacyStoreURL: URL { ModelConfiguration(cloudKitDatabase: .none).url }

    /// Moves a catalogue from the old shared location to ``storeURL``, once. Only a store that is
    /// ours is moved: `default.store` is the name any SwiftData app that has not chosen another gets,
    /// so the file is looked into first and left alone if it holds none of our tables.
    /// Returns whether it moved anything.
    @discardableResult
    public static func adoptLegacyStore(from legacy: URL, to target: URL) -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: legacy.path), looksLikeOurs(legacy) else { return false }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            // The database and its journal files go together, or not at all.
            var moved: [(URL, URL)] = []
            for suffix in ["", "-wal", "-shm"] {
                let from = URL(fileURLWithPath: legacy.path + suffix), to = URL(fileURLWithPath: target.path + suffix)
                guard fm.fileExists(atPath: from.path) else { continue }
                do { try fm.moveItem(at: from, to: to); moved.append((from, to)) } catch {
                    for (original, now) in moved { try? fm.moveItem(at: now, to: original) }
                    throw error
                }
            }
            CerberusLog.info("store", "moved the catalogue from \(legacy.path) to \(target.path)")
            return true
        } catch {
            CerberusLog.error("store", "could not move the catalogue to its own folder; it stays where it is", error)
            return false
        }
    }

    /// True when a SQLite file has the table our host entity makes. Looks at a copy, with its write-ahead
    /// log beside it: recent changes can still be in the log and not in the main file, and opening the
    /// real one would be allowed to write to it (a checkpoint), which is not ours to do to another app's store.
    static func looksLikeOurs(_ url: URL) -> Bool {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("cerberus-store-check-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: folder) }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: url.path + suffix) {
                try fm.copyItem(atPath: url.path + suffix, toPath: folder.appendingPathComponent("check.store" + suffix).path)
            }
        } catch { return false }

        var db: OpaquePointer?
        guard sqlite3_open_v2(folder.appendingPathComponent("check.store").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { sqlite3_close(db); return false }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'ZSSHHOST'", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    /// The models as text: entity by entity, every attribute and relationship with its type and
    /// whether it is optional. The frozen schema's fingerprint, compared in the tests.
    public static func schemaDescription() -> [String] {
        var lines: [String] = []
        for entity in Schema(versionedSchema: CerberusSchemaCurrent.self).entities.sorted(by: { $0.name < $1.name }) {
            lines.append(entity.name)
            for attribute in entity.attributes.sorted(by: { $0.name < $1.name }) {
                var type = String(describing: attribute.valueType)
                if attribute.isOptional, type.hasPrefix("Optional<"), type.hasSuffix(">") { type = String(type.dropFirst(9).dropLast()) }
                lines.append("  \(attribute.name): \(type)\(attribute.isOptional ? "?" : "")\(attribute.isUnique ? " unique" : "")")
            }
            for relationship in entity.relationships.sorted(by: { $0.name < $1.name }) {
                lines.append("  -> \(relationship.name): \(relationship.destination)\(relationship.isOptional ? "?" : "") \(relationship.deleteRule) inverse=\(relationship.inverseName ?? "none")")
            }
        }
        return lines
    }
}
