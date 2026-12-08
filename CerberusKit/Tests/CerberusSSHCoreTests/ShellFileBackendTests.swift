import Testing
import Foundation
@testable import CerberusSSHCore

/// Runs commands with the local `/bin/sh`, as a server's shell would: the backend's commands are the real ones.
struct LocalShellExecutor: RemoteExecuting {
    func start(_ command: String) async throws -> any RemoteProcess { try LocalShellProcess(command) }
}

final class LocalShellProcess: RemoteProcess, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), error = Pipe()
    private var iterator: AsyncStream<[UInt8]>.Iterator
    private let exited = DispatchSemaphore(value: 0)
    private let state = NSLock()
    private var hasExited = false
    private let errors = NSLock()
    private var errorBytes: [UInt8] = []

    init(_ command: String) throws {
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        iterator = stream.makeAsyncIterator()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardInput = input; process.standardOutput = output; process.standardError = error
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; continuation.finish() } else { continuation.yield(Array(data)) }
        }
        error.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { self?.errors.withLock { self?.errorBytes += data } }
        }
        process.terminationHandler = { [weak self] _ in self?.state.withLock { self?.hasExited = true }; self?.exited.signal() }
        try process.run()
    }

    func write(_ bytes: [UInt8]) async throws { try input.fileHandleForWriting.write(contentsOf: Data(bytes)) }
    func closeInput() async { try? input.fileHandleForWriting.close() }
    func read() async throws -> [UInt8]? {
        if let chunk = await iterator.next() { return chunk }
        // Foundation's waitUntilExit can miss the end of a process when called from a concurrency thread.
        if !state.withLock({ hasExited }) {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { [exited] in _ = exited.wait(timeout: .now() + 10); done.resume() }
            }
        }
        return nil
    }
    func errorText() async -> String { errors.withLock { String(decoding: errorBytes, as: UTF8.self) } }
    func exitStatus() async -> Int? { state.withLock { hasExited } ? Int(process.terminationStatus) : nil }
    func close() async { if process.isRunning { process.terminate() } }
}

@Suite("A server's files through its shell", .serialized)
struct ShellFileBackendTests {
    private let shell = ShellFileBackend(executor: LocalShellExecutor(), displayName: "shell")
    private let local = LocalFileBackend()

    private func makeRoot() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cerberus-shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func write(_ path: String, _ bytes: [UInt8]) throws {
        try FileManager.default.createDirectory(atPath: POSIXPath.parent(path), withIntermediateDirectories: true)
        try Data(bytes).write(to: URL(fileURLWithPath: path))
    }

    private func read(_ path: String) -> [UInt8]? { FileManager.default.contents(atPath: path).map { Array($0) } }

    @Test("A listing has names (with spaces and quotes), sizes, modes, folders and links to folders")
    func listing() async throws {
        let root = try makeRoot()
        try write(root + "/plain.txt", [1, 2, 3])
        try write(root + "/with space.txt", [])
        try write(root + "/it's.txt", [9])
        try write(root + "/dir/inner", [1])
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: root + "/plain.txt")
        try FileManager.default.createSymbolicLink(atPath: root + "/linkdir", withDestinationPath: "dir")
        try FileManager.default.createSymbolicLink(atPath: root + "/linkfile", withDestinationPath: "plain.txt")

        let entries = Dictionary(uniqueKeysWithValues: try await shell.list(root).map { ($0.name, $0) })
        #expect(Set(entries.keys) == ["plain.txt", "with space.txt", "it's.txt", "dir", "linkdir", "linkfile"])
        #expect(entries["plain.txt"]?.size == 3 && entries["plain.txt"]?.mode == 0o750)
        #expect(entries["with space.txt"]?.size == 0)
        #expect(entries["dir"]?.isDirectory == true && entries["dir"]?.isSymlink == false)
        #expect(entries["linkdir"]?.isDirectory == true && entries["linkdir"]?.isSymlink == true)
        #expect(entries["linkfile"]?.isDirectory == false && entries["linkfile"]?.isSymlink == true)
        #expect(entries["plain.txt"]?.path == root + "/plain.txt")
        #expect(entries["plain.txt"]?.uid == UInt32(getuid()))
        let age = Date().timeIntervalSince(try #require(entries["plain.txt"]?.modified))
        #expect(abs(age) < 120, "modified time off by \(age) s")
    }

    @Test("stat finds a file, a folder and a link, and says nil for what is not there")
    func stating() async throws {
        let root = try makeRoot()
        try write(root + "/a b.txt", [1, 2])
        let file = try #require(try await shell.stat(root + "/a b.txt"))
        #expect(file.name == "a b.txt" && file.size == 2 && !file.isDirectory)
        #expect(try await shell.stat(root)?.isDirectory == true)
        #expect(try await shell.stat(root + "/missing") == nil)
    }

    @Test("Folders, renames, removal, permissions, times, links and owners")
    func changes() async throws {
        let root = try makeRoot()
        try await shell.makeDirectory(root + "/new dir")
        #expect(try await shell.stat(root + "/new dir")?.isDirectory == true)
        try write(root + "/f", [1])
        try await shell.rename(root + "/f", to: root + "/g h")
        #expect(read(root + "/g h") == [1] && read(root + "/f") == nil)
        try await shell.setPermissions(root + "/g h", 0o600)
        #expect(try await shell.stat(root + "/g h")?.mode == 0o600)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        try await shell.setModified(root + "/g h", when)
        #expect(FileManager.default.fileExists(atPath: root + "/g h"))
        let mtime = try #require(try FileManager.default.attributesOfItem(atPath: root + "/g h")[.modificationDate] as? Date)
        #expect(abs(mtime.timeIntervalSince(when)) < 60)
        try await shell.makeSymlink(at: root + "/l", to: "g h")
        #expect(try await shell.readLink(root + "/l") == "g h")
        try await shell.setOwner(root + "/g h", uid: UInt32(getuid()), gid: UInt32(getgid()))
        try await shell.remove(root + "/g h", isDirectory: false)
        try await shell.remove(root + "/new dir", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: root + "/g h") && !FileManager.default.fileExists(atPath: root + "/new dir"))
        await #expect(throws: RemoteCommandFailed.self) { try await shell.remove(root + "/nothing", isDirectory: true) }
    }

    @Test("Reads go forward, and a read at another offset starts from there")
    func reading() async throws {
        let root = try makeRoot()
        let bytes = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 8) }
        try write(root + "/f.bin", bytes)
        let reader = try await shell.openRead(root + "/f.bin")
        let first = try await reader.read(offset: 0, length: 70_000)
        #expect(first == Array(bytes[0..<70_000]))
        let next = try await reader.read(offset: 70_000, length: 70_000)
        #expect(next == Array(bytes[70_000..<140_000]))
        let jumped = try await reader.read(offset: 150_000, length: 100_000)   // a later offset: tail from there
        #expect(jumped == Array(bytes[150_000...]))
        #expect(try await reader.read(offset: 200_000, length: 10).isEmpty)
        await reader.close()
        let missing = try await shell.openRead(root + "/missing")
        await #expect(throws: RemoteCommandFailed.self) { _ = try await missing.read(offset: 0, length: 10) }
    }

    @Test("A write makes the file; carrying on adds to it; out of order is refused; a refusal shows at the end")
    func writing() async throws {
        let root = try makeRoot()
        let writer = try await shell.openWrite(root + "/out", keepingContent: false)
        try await writer.write(offset: 0, data: [1, 2, 3])
        try await writer.write(offset: 3, data: [4, 5])
        try await writer.finish()
        #expect(read(root + "/out") == [1, 2, 3, 4, 5])

        let more = try await shell.openWrite(root + "/out", keepingContent: true)
        await #expect(throws: RemoteCommandFailed.self) { try await more.write(offset: 0, data: [9]) }
        try await more.write(offset: 5, data: [6])
        try await more.finish()
        #expect(read(root + "/out") == [1, 2, 3, 4, 5, 6])

        let empty = try await shell.openWrite(root + "/empty", keepingContent: false)
        try await empty.finish()
        #expect(read(root + "/empty") == [])

        let denied = try await shell.openWrite(root + "/no/such/dir/f", keepingContent: false)
        await #expect(throws: RemoteCommandFailed.self) { try await denied.finish() }
    }

    @Test("The transfer engine copies a folder both ways, links and all, and resumes an upload")
    func engineBothWays() async throws {
        let src = try makeRoot(), serverSide = try makeRoot(), back = try makeRoot()
        let big = (0..<(32 * 1024 * 5 + 99)).map { UInt8(truncatingIfNeeded: $0 &* 13) }
        try write(src + "/tree/big.bin", big)
        try write(src + "/tree/sub/small.txt", [7])
        try FileManager.default.createSymbolicLink(atPath: src + "/tree/link", withDestinationPath: "sub")
        let tree = try #require(try await local.stat(src + "/tree"))

        let up = try await TransferEngine.run(
            TransferRequest(source: local, sources: [tree], destination: shell, destinationDirectory: serverSide),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(up.failures.isEmpty && up.filesCopied == 2 && up.linksCopied == 1)
        #expect(read(serverSide + "/tree/big.bin") == big && read(serverSide + "/tree/sub/small.txt") == [7])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: serverSide + "/tree/link") == "sub")

        let remoteTree = try #require(try await shell.stat(serverSide + "/tree"))
        let down = try await TransferEngine.run(
            TransferRequest(source: shell, sources: [remoteTree], destination: local, destinationDirectory: back),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(down.failures.isEmpty && down.filesCopied == 2)
        #expect(read(back + "/tree/big.bin") == big)

        // An upload that stopped part way carries on from the end of what is there.
        let have = 200_000
        try write(serverSide + "/big.bin" + TransferEngine.partialSuffix, Array(big.prefix(have)))
        let file = try #require(try await local.stat(src + "/tree/big.bin"))
        let resumed = try await TransferEngine.run(
            TransferRequest(source: local, sources: [file], destination: shell, destinationDirectory: serverSide),
            conflict: { _ in ConflictResolution(.resume) }, progress: { _ in })
        #expect(resumed.failures.isEmpty && resumed.resumeRestarted == 0)
        #expect(read(serverSide + "/big.bin") == big)
    }
}
