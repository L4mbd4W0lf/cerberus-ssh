import Foundation
import SwiftData
import CerberusModels

/// Ends the state where this Mac and iCloud Keychain hold two different vault keys, keeping this Mac's own.
///
/// Turning the iCloud key off cannot just move the key: another one is already on this Mac, and everything sealed
/// under the iCloud key would be lost. So first everything is sealed under this Mac's key, then the iCloud key is
/// removed. A step that fails leaves both keys in place, and everything still opens (the vault opens whatever is
/// sealed under either key), so it can be run again.
public enum VaultKeyMerge {
    public struct Report: Equatable, Sendable {
        /// Saved credentials and keys sealed under the iCloud key, now sealed under this Mac's.
        public var itemsResealed = 0
        /// Session recordings sealed under the iCloud key, now sealed under this Mac's.
        public var recordingsResealed = 0
        /// Recordings that open under neither key, or are damaged, and so were left as they were.
        public var recordingsLeftAlone = 0
    }

    /// Re-seals every vault item and session recording under this Mac's key and removes the iCloud key.
    /// Throws, with nothing removed, when a vault item opens under neither key.
    @MainActor
    public static func mergeKeepingThisMacsKey(
        vault: Vault, context: ModelContext, recordings: RecordingStore
    ) async throws -> Report {
        var report = Report()
        guard try await vault.hasKeyConflict() else { return report }

        // Credentials first, all worked out before any is changed.
        let items = try context.fetch(FetchDescriptor<VaultItem>())
        var changes: [(item: VaultItem, sealed: VaultCrypto.Sealed)] = []
        for item in items {
            do {
                if let sealed = try await vault.resealedUnderLocalKey(item.sealed, id: item.id) {
                    changes.append((item, sealed))
                }
            } catch VaultError.dataKeyMissing {
                throw VaultError.dataKeyMissing
            } catch {
                throw VaultError.unreadableUnderEitherKey("A saved credential")
            }
        }
        for change in changes { change.item.apply(change.sealed) }
        do { try context.save() } catch {
            context.rollback()
            throw error
        }
        report.itemsResealed = changes.count

        // Then the recordings, whose key comes from the data key.
        let keys = try await vault.recordingKeys()
        if let local = keys.local {
            let old = [keys.shared].compactMap { $0 }
            for entry in recordings.entries() {
                switch try RecordingRekey.rekey(url: entry.url, from: old, to: local) {
                case .rekeyed: report.recordingsResealed += 1
                case .alreadyCurrent: break
                case .unreadable: report.recordingsLeftAlone += 1
                }
            }
        }

        try await vault.discardSharedKey()
        return report
    }
}
