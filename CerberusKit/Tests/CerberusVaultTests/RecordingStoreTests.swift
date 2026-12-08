import Testing
import Foundation
@testable import CerberusVault

@Suite("Session recording store", .serialized)
struct RecordingStoreTests {
    private func makeStore() -> RecordingStore {
        RecordingStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cerberus-logstore-\(UUID().uuidString)"))
    }

    @discardableResult
    private func addRecording(_ store: RecordingStore, host: UUID, bytes: Int, age days: Double = 0) throws -> URL {
        let url = store.newRecordingURL(hostID: host, at: Date().addingTimeInterval(-days * 86_400))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)], ofItemAtPath: url.path)
        return url
    }

    @Test("Logs are filed under their host, named by start time")
    func paths() {
        let store = makeStore()
        let host = UUID()
        let url = store.newRecordingURL(hostID: host, at: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(url.deletingLastPathComponent().lastPathComponent == host.uuidString)
        #expect(url.pathExtension == "clog")
        #expect(url.lastPathComponent.hasPrefix("2023"))
    }

    @Test("Two sessions in the same second get different files")
    func noOverwrite() throws {
        let store = makeStore()
        defer { store.deleteAll() }
        let host = UUID()
        let date = Date()
        let first = store.newRecordingURL(hostID: host, at: date)
        try FileManager.default.createDirectory(at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: first)
        #expect(store.newRecordingURL(hostID: host, at: date) != first)
    }

    @Test("Entries list newest first, with size and host")
    func listing() throws {
        let store = makeStore()
        defer { store.deleteAll() }
        let a = UUID(), b = UUID()
        try addRecording(store, host: a, bytes: 100, age: 5)
        try addRecording(store, host: b, bytes: 300, age: 1)

        let entries = store.entries()
        #expect(entries.count == 2)
        #expect(entries.first?.hostID == b && entries.first?.size == 300)
        #expect(store.totalBytes == 400)
    }

    @Test("Non-log files are ignored")
    func ignoresOthers() throws {
        let store = makeStore()
        defer { store.deleteAll() }
        let host = UUID()
        let log = try addRecording(store, host: host, bytes: 10)
        try Data([1]).write(to: log.deletingLastPathComponent().appendingPathComponent("notes.txt"))
        #expect(store.entries().count == 1)
    }

    @Test("Delete all removes every log and the folder")
    func deleteAll() throws {
        let store = makeStore()
        try addRecording(store, host: UUID(), bytes: 10)
        try addRecording(store, host: UUID(), bytes: 10)
        #expect(store.deleteAll() == 2)
        #expect(store.entries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.baseDirectory.path))
    }

    @Test("Deleting a host's last log removes its empty folder")
    func tidiesFolders() throws {
        let store = makeStore()
        defer { store.deleteAll() }
        let host = UUID()
        try addRecording(store, host: host, bytes: 10)
        store.delete(try #require(store.entries().first))
        #expect(!FileManager.default.fileExists(atPath: store.baseDirectory.appendingPathComponent(host.uuidString).path))
    }

    @Test("Retention removes logs past their age, and the oldest when over the size cap")
    func retention() throws {
        let store = makeStore()
        defer { store.deleteAll() }
        let host = UUID()
        try addRecording(store, host: host, bytes: 600_000, age: 40)       // too old
        try addRecording(store, host: host, bytes: 700_000, age: 3)
        try addRecording(store, host: host, bytes: 700_000, age: 1)

        #expect(store.enforceRetention(maxAgeDays: 30, maxMegabytes: 0) == 1)
        #expect(store.entries().count == 2)

        // 1 MB cap: the two remaining logs total ~1.4 MB, so the older of them goes.
        #expect(store.enforceRetention(maxAgeDays: 0, maxMegabytes: 1) == 1)
        #expect(store.entries().count == 1)
        #expect(store.entries().first?.size == 700_000)
    }

    @Test("An empty or missing store is fine")
    func empty() {
        let store = makeStore()
        #expect(store.entries().isEmpty)
        #expect(store.totalBytes == 0)
        #expect(store.enforceRetention(maxAgeDays: 30, maxMegabytes: 100) == 0)
    }
}
