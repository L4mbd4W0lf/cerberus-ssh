import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("Editing a server's file here", .serialized)
struct RemoteEditSessionTests {
    private let backend = LocalFileBackend()

    private func makeRoot() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cerberus-edit-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func read(_ path: String) -> String? { FileManager.default.contents(atPath: path).flatMap { String(data: $0, encoding: .utf8) } }

    private func edit(_ text: String, at url: URL, after seconds: TimeInterval = 2) throws {
        try Data(text.utf8).write(to: url)
        // Modification times are only kept to the nanosecond; make the change certain to show.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(seconds)], ofItemAtPath: url.path)
    }

    @Test("A save is fetched, edited and sent back, with the old permissions")
    func roundTrip() async throws {
        let root = try makeRoot()
        let remotePath = root + "/app.conf"
        try Data("one".utf8).write(to: URL(fileURLWithPath: remotePath))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: remotePath)

        let session = RemoteEditSession(remote: backend, path: remotePath, interval: .seconds(3600))
        try await session.start()
        #expect(read(session.localURL.path) == "one")
        #expect(await session.state == .watching)

        try edit("two", at: session.localURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: session.localURL.path)
        await session.poll()   // sees the change
        #expect(read(remotePath) == "one")   // not yet: it has to hold still for a look
        await session.poll()
        #expect(read(remotePath) == "two")
        if case .uploaded = await session.state {} else { Issue.record("not uploaded: \(await session.state)") }
        let mode = (try FileManager.default.attributesOfItem(atPath: remotePath)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)

        let kept = await session.finish()
        #expect(kept == nil && !FileManager.default.fileExists(atPath: session.localURL.path))
    }

    @Test("A file that changed on the server is not overwritten, unless asked")
    func serverChanged() async throws {
        let root = try makeRoot()
        let remotePath = root + "/a.txt"
        try Data("v1".utf8).write(to: URL(fileURLWithPath: remotePath))
        let session = RemoteEditSession(remote: backend, path: remotePath, interval: .seconds(3600))
        try await session.start()

        // Someone else changes the server's copy, then the local one is saved.
        try Data("theirs!".utf8).write(to: URL(fileURLWithPath: remotePath))
        try edit("mine", at: session.localURL)
        await session.poll(); await session.poll()
        #expect(await session.state == .serverChanged)
        #expect(read(remotePath) == "theirs!")

        await session.poll()   // nothing new locally: not tried again
        #expect(await session.state == .serverChanged)

        await session.uploadAnyway()
        #expect(read(remotePath) == "mine")
        if case .uploaded = await session.state {} else { Issue.record("not uploaded: \(await session.state)") }
        await session.finish()
    }

    @Test("Stopping sends a save that was not sent yet, and keeps a copy that cannot be sent")
    func finishing() async throws {
        let root = try makeRoot()
        let remotePath = root + "/b.txt"
        try Data("x".utf8).write(to: URL(fileURLWithPath: remotePath))

        let first = RemoteEditSession(remote: backend, path: remotePath, interval: .seconds(3600))
        try await first.start()
        try edit("saved just before closing", at: first.localURL)
        #expect(await first.finish() == nil)
        #expect(read(remotePath) == "saved just before closing")

        let second = RemoteEditSession(remote: backend, path: remotePath, interval: .seconds(3600))
        try await second.start()
        try Data("other".utf8).write(to: URL(fileURLWithPath: remotePath))
        try edit("lost?", at: second.localURL)
        let kept = await second.finish()
        #expect(kept == second.localURL && read(second.localURL.path) == "lost?")
        #expect(read(remotePath) == "other")
        try? FileManager.default.removeItem(at: second.localURL.deletingLastPathComponent())
    }

    @Test("A file that is not there cannot be opened for editing")
    func missing() async throws {
        let session = RemoteEditSession(remote: backend, path: try makeRoot() + "/nope", interval: .seconds(3600))
        await #expect(throws: (any Error).self) { try await session.start() }
    }
}
