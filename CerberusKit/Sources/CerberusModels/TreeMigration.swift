import Foundation
import SwiftData

/// The step from 1.3.0 to 1.4.0: every host group becomes a folder node, and every host gets a node of its
/// own under the folder it was in. What the old store held that the new one has no place for (the custom
/// order, the groups' sort index) is dropped.
///
/// A custom stage is two halves with the old schema in the first and the new one in the second, so what
/// the groups were is read in `willMigrate` and held here until `didMigrate` builds the nodes from it.
enum CerberusTreeMigration {
    private struct FolderRecord { var id: UUID; var name: String; var colorTag: String?; var parentID: UUID? }

    private struct Snapshot {
        var folders: [FolderRecord] = []
        /// Each host's group, by host id; a host with none is not in the table.
        var folderOfHost: [UUID: UUID] = [:]
    }

    private static let held = Held()

    private final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshot = Snapshot()
        func store(_ new: Snapshot) { lock.lock(); snapshot = new; lock.unlock() }
        func take() -> Snapshot { lock.lock(); defer { lock.unlock() }; let taken = snapshot; snapshot = Snapshot(); return taken }
    }

    static let stage = MigrationStage.custom(
        fromVersion: CerberusSchemaV4.self, toVersion: CerberusSchemaCurrent.self,
        willMigrate: { context in
            var snapshot = Snapshot()
            for group in try context.fetch(FetchDescriptor<CerberusSchemaV4.HostGroup>()) {
                snapshot.folders.append(.init(id: group.id, name: group.name, colorTag: group.colorTag, parentID: group.parent?.id))
            }
            for host in try context.fetch(FetchDescriptor<CerberusSchemaV4.SSHHost>()) {
                if let group = host.group { snapshot.folderOfHost[host.id] = group.id }
            }
            held.store(snapshot)
        },
        didMigrate: { context in
            let snapshot = held.take()
            var folders: [UUID: TreeNode] = [:]
            for record in snapshot.folders {
                let folder = TreeNode(id: record.id, name: record.name, colorTag: record.colorTag, sortOrder: 0)
                context.insert(folder)
                folders[record.id] = folder
            }
            for record in snapshot.folders {
                folders[record.id]?.parent = record.parentID.flatMap { folders[$0] }
            }
            for host in try context.fetch(FetchDescriptor<SSHHost>()) where host.node == nil {
                let node = TreeNode(sortOrder: 0, parent: snapshot.folderOfHost[host.id].flatMap { folders[$0] }, host: host)
                context.insert(node)
            }
            try context.save()
        }
    )
}
