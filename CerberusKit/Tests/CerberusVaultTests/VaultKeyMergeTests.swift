import Testing
import Foundation
import SwiftData
import CryptoKit
import CerberusModels
@testable import CerberusVault

/// Turning off the iCloud vault key when this Mac holds a different one of its own: everything is sealed under this
/// Mac's key first, and only then is the iCloud key removed.
@MainActor
@Suite("Merging two vault keys", .serialized)
struct VaultKeyMergeTests {
    /// What the Keychain holds: a key in iCloud Keychain and one on this Mac only. The iCloud one comes first, as in
    /// the real store.
    private final class TwoKeys: DataKeyStore, @unchecked Sendable {
        var shared: SymmetricKey?
        var local: SymmetricKey?
        init(shared: SymmetricKey?, local: SymmetricKey?) { self.shared = shared; self.local = local }
        func loadAllKeys() throws -> [SymmetricKey] { [shared, local].compactMap { $0 } }
        func loadKey() throws -> SymmetricKey? { try loadAllKeys().first }
        func loadKeyVariants() throws -> (shared: SymmetricKey?, local: SymmetricKey?) { (shared, local) }
        func discardSharedKey() throws { shared = nil }
        func storeKey(_ key: SymmetricKey, synchronizable: Bool) throws { local = key }
        func deleteKey() throws { shared = nil; local = nil }
        func setSynchronizable(_ synchronizable: Bool) throws {}
    }

    private let icloud = SymmetricKey(size: .bits256)
    private let mine = SymmetricKey(size: .bits256)

    private func makeContext() throws -> ModelContext {
        ModelContext(try CerberusSchema.localContainer(inMemory: true))
    }

    private func recordings() -> RecordingStore {
        RecordingStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cerberus-merge-\(UUID().uuidString)"))
    }

    /// A vault holding only `key`, to make things sealed under it.
    private func vault(holding key: SymmetricKey) -> Vault {
        Vault(keyStore: TwoKeys(shared: nil, local: key))
    }

    private func item(_ password: String, under key: SymmetricKey, in context: ModelContext) async throws -> VaultItem {
        let made = try await VaultItemBridge.makeItem(for: .password(password), using: vault(holding: key))
        context.insert(made)
        return made
    }

    private func record(under key: SymmetricKey, in store: RecordingStore, text: String) async throws -> URL {
        let url = store.newRecordingURL(hostID: UUID())
        let writer = try RecordingWriter(
            url: url, key: try await vault(holding: key).sessionRecordingKey(),
            meta: RecordingMeta(hostName: "h", hostname: "h.example", username: "u")
        )
        writer.output(Array(text.utf8))
        writer.close()
        return url
    }

    private func read(_ url: URL, with key: SymmetricKey) async throws -> String {
        let contents = try RecordingReader.read(url: url, key: try await vault(holding: key).sessionRecordingKey())
        return contents.events.compactMap { event -> String? in
            if case .output(_, let bytes) = event { String(decoding: bytes, as: UTF8.self) } else { nil }
        }.joined()
    }

    @Test("Two different keys are a conflict; the same key, or one, is not")
    func detectsConflict() async throws {
        #expect(try await Vault(keyStore: TwoKeys(shared: icloud, local: mine)).hasKeyConflict())
        #expect(try await !Vault(keyStore: TwoKeys(shared: icloud, local: icloud)).hasKeyConflict())
        #expect(try await !Vault(keyStore: TwoKeys(shared: icloud, local: nil)).hasKeyConflict())
        #expect(try await !Vault(keyStore: TwoKeys(shared: nil, local: mine)).hasKeyConflict())
    }

    @Test("Everything ends up under this Mac's key alone, and still opens")
    func merges() async throws {
        let context = try makeContext(), store = recordings()
        let fromICloud = try await item("sealed-under-icloud", under: icloud, in: context)
        let fromMine = try await item("sealed-under-mine", under: mine, in: context)
        let mineBefore = fromMine.sealed
        let logICloud = try await record(under: icloud, in: store, text: "icloud log")
        let logMine = try await record(under: mine, in: store, text: "my log")

        let keys = TwoKeys(shared: icloud, local: mine)
        let vault = Vault(keyStore: keys)
        let report = try await VaultKeyMerge.mergeKeepingThisMacsKey(vault: vault, context: context, recordings: store)

        #expect(report == .init(itemsResealed: 1, recordingsResealed: 1, recordingsLeftAlone: 0))
        #expect(keys.shared == nil && keys.local != nil)
        #expect(try await !vault.hasKeyConflict())
        // Under this Mac's key alone, with no help from the iCloud one.
        let aloneID = fromICloud.id
        #expect(try await self.vault(holding: mine).reveal(fromICloud.sealed, id: aloneID) == .password("sealed-under-icloud"))
        #expect(try await vault.reveal(fromMine.sealed, id: fromMine.id) == .password("sealed-under-mine"))
        #expect(fromMine.sealed == mineBefore, "an item already under this Mac's key is not touched")
        #expect(try await read(logICloud, with: mine) == "icloud log")
        #expect(try await read(logMine, with: mine) == "my log")
        #expect(try context.fetch(FetchDescriptor<VaultItem>()).count == 2)
    }

    @Test("Running it again changes nothing")
    func idempotent() async throws {
        let context = try makeContext(), store = recordings()
        _ = try await item("x", under: icloud, in: context)
        let vault = Vault(keyStore: TwoKeys(shared: icloud, local: mine))
        _ = try await VaultKeyMerge.mergeKeepingThisMacsKey(vault: vault, context: context, recordings: store)
        let again = try await VaultKeyMerge.mergeKeepingThisMacsKey(vault: vault, context: context, recordings: store)
        #expect(again == .init())
    }

    @Test("An item that opens under neither key stops the merge, with nothing changed")
    func unreadableItemStops() async throws {
        let context = try makeContext(), store = recordings()
        let good = try await item("good", under: icloud, in: context)
        _ = try await item("lost", under: SymmetricKey(size: .bits256), in: context)
        let before = good.sealed
        let keys = TwoKeys(shared: icloud, local: mine)
        let vault = Vault(keyStore: keys)

        await #expect(throws: VaultError.self) {
            _ = try await VaultKeyMerge.mergeKeepingThisMacsKey(vault: vault, context: context, recordings: store)
        }
        #expect(keys.shared != nil, "the iCloud key stays")
        #expect(good.sealed == before)
        #expect(try await vault.reveal(good.sealed, id: good.id) == .password("good"))
    }

    @Test("A recording that opens under neither key is left alone and does not stop the merge")
    func unreadableRecordingIsLeft() async throws {
        let context = try makeContext(), store = recordings()
        let stranger = try await record(under: SymmetricKey(size: .bits256), in: store, text: "someone else's")
        let bytes = try Data(contentsOf: stranger)
        let keys = TwoKeys(shared: icloud, local: mine)
        let report = try await VaultKeyMerge.mergeKeepingThisMacsKey(
            vault: Vault(keyStore: keys), context: context, recordings: store)
        #expect(report.recordingsLeftAlone == 1 && keys.shared == nil)
        #expect(try Data(contentsOf: stranger) == bytes)
    }

    @Test("Nothing to do without a conflict")
    func noConflict() async throws {
        let context = try makeContext()
        let keys = TwoKeys(shared: icloud, local: nil)
        let report = try await VaultKeyMerge.mergeKeepingThisMacsKey(
            vault: Vault(keyStore: keys), context: context, recordings: recordings())
        #expect(report == .init() && keys.shared != nil)
    }

    @Test("A recording is rewritten frame by frame, keeping its content, and a half-written last frame is dropped")
    func rekeysRecordings() throws {
        let store = recordings()
        let old = SymmetricKey(size: .bits256), new = SymmetricKey(size: .bits256)
        let url = store.newRecordingURL(hostID: UUID())
        let writer = try RecordingWriter(url: url, key: old, meta: RecordingMeta(hostName: "h", hostname: "h", username: "u"))
        writer.output(Array("first".utf8)); writer.flush()
        writer.output(Array("second".utf8)); writer.close()
        var data = try Data(contentsOf: url)
        data.append(contentsOf: [0, 0, 0, 200, 1, 2, 3])   // a frame cut off by a crash
        try data.write(to: url)

        #expect(try RecordingRekey.rekey(url: url, from: [old], to: new) == .rekeyed)
        let contents = try RecordingReader.read(url: url, key: new)
        #expect(contents.events.count == 2)
        #expect(throws: RecordingError.self) { _ = try RecordingReader.read(url: url, key: old) }
        #expect(try RecordingRekey.rekey(url: url, from: [old], to: new) == .alreadyCurrent)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}
