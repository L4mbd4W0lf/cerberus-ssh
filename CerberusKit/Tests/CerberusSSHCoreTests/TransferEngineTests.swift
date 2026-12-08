import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("Transfer engine", .serialized)
struct TransferEngineTests {
    private let backend = LocalFileBackend()

    private func makeRoot() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cerberus-xfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func write(_ path: String, _ bytes: [UInt8]) throws {
        try FileManager.default.createDirectory(atPath: POSIXPath.parent(path), withIntermediateDirectories: true)
        try Data(bytes).write(to: URL(fileURLWithPath: path))
    }

    private func read(_ path: String) -> [UInt8]? { FileManager.default.contents(atPath: path).map { Array($0) } }

    private func copy(_ names: [String], from src: String, to dst: String,
                      answer: ConflictResolution = ConflictResolution(.replace)) async throws -> TransferSummary {
        var entries: [FileEntry] = []
        for name in names { entries.append(try #require(try await backend.stat(POSIXPath.join(src, name)))) }
        return try await TransferEngine.run(
            TransferRequest(source: backend, sources: entries, destination: backend, destinationDirectory: dst),
            conflict: { _ in answer }, progress: { _ in })
    }

    @Test("A file bigger than a window of chunks arrives intact")
    func largeFile() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        let bytes = (0..<(32 * 1024 * 9 + 123)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }
        try write(src + "/big.bin", bytes)
        let summary = try await copy(["big.bin"], from: src, to: dst)
        #expect(read(dst + "/big.bin") == bytes)
        #expect(summary.filesCopied == 1 && summary.bytesCopied == UInt64(bytes.count) && summary.failures.isEmpty)
    }

    @Test("An empty file is copied")
    func emptyFile() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/e", [])
        _ = try await copy(["e"], from: src, to: dst)
        #expect(read(dst + "/e") == [])
    }

    @Test("A folder is copied with everything below it, including empty folders")
    func tree() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/d/a.txt", [1]); try write(src + "/d/sub/b.txt", [2, 2])
        try FileManager.default.createDirectory(atPath: src + "/d/empty", withIntermediateDirectories: true)
        let summary = try await copy(["d"], from: src, to: dst)
        #expect(read(dst + "/d/a.txt") == [1] && read(dst + "/d/sub/b.txt") == [2, 2])
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: dst + "/d/empty", isDirectory: &isDir) && isDir.boolValue)
        #expect(summary.filesCopied == 2)
    }

    @Test("Permissions are kept")
    func permissions() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/run.sh", [1]); try await backend.setPermissions(src + "/run.sh", 0o755)
        _ = try await copy(["run.sh"], from: src, to: dst)
        #expect(try await backend.stat(dst + "/run.sh")?.mode == 0o755)
    }

    @Test("Replace overwrites, skip leaves the old file, keep both adds a copy")
    func conflicts() async throws {
        for (choice, oldKept, copyMade) in [(ConflictChoice.replace, false, false), (.skip, true, false), (.keepBoth, true, true)] {
            let src = try makeRoot(), dst = try makeRoot()
            try write(src + "/f.txt", [9]); try write(dst + "/f.txt", [1])
            let summary = try await copy(["f.txt"], from: src, to: dst, answer: ConflictResolution(choice))
            #expect((read(dst + "/f.txt") == [1]) == oldKept, "\(choice)")
            #expect((read(dst + "/f (copy).txt") == [9]) == copyMade, "\(choice)")
            #expect(summary.skippedExisting == (choice == .skip ? 1 : 0))
        }
    }

    @Test("An answer marked 'apply to all' is asked for once")
    func applyToAll() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        for n in 1...3 { try write(src + "/d/\(n)", [UInt8(n)]); try write(dst + "/d/\(n)", [0]) }
        let asked = Counter()
        let entry = try #require(try await backend.stat(src + "/d"))
        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in asked.bump(); return ConflictResolution(.skip, applyToAll: true) }, progress: { _ in })
        #expect(asked.value == 1)
        #expect(read(dst + "/d/2") == [0])
    }

    @Test("Folders that exist on both sides are merged without asking")
    func merge() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/d/new", [1]); try write(dst + "/d/old", [2])
        let asked = Counter()
        let entry = try #require(try await backend.stat(src + "/d"))
        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in asked.bump(); return ConflictResolution(.replace) }, progress: { _ in })
        #expect(asked.value == 0 && read(dst + "/d/new") == [1] && read(dst + "/d/old") == [2])
    }

    @Test("Cancelling at a conflict stops the transfer")
    func cancelAtConflict() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/f", [1]); try write(dst + "/f", [2])
        await #expect(throws: CancellationError.self) {
            _ = try await self.copy(["f"], from: src, to: dst, answer: ConflictResolution(.cancel))
        }
        #expect(read(dst + "/f") == [2])
    }

    @Test("A link is made again, pointing where it pointed, and is not followed")
    func links() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/real", [1])
        try FileManager.default.createSymbolicLink(atPath: src + "/link", withDestinationPath: "real")
        try FileManager.default.createSymbolicLink(atPath: src + "/dangling", withDestinationPath: "/nowhere/at/all")
        let summary = try await copy(["link", "real", "dangling"], from: src, to: dst)
        #expect(summary.linksCopied == 2 && summary.filesCopied == 1 && summary.skippedLinks == 0)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dst + "/link") == "real")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dst + "/dangling") == "/nowhere/at/all")
    }

    /// A stand-in for another place: the same disk, but not "the same location", so a move has to copy.
    private struct ElsewhereBackend: FileBackend {
        let inner = LocalFileBackend(name: "elsewhere")
        var displayName: String { "elsewhere" }
        var isRemote: Bool { false }
        func home() async throws -> String { try await inner.home() }
        func list(_ path: String) async throws -> [FileEntry] { try await inner.list(path) }
        func stat(_ path: String) async throws -> FileEntry? { try await inner.stat(path) }
        func makeDirectory(_ path: String) async throws { try await inner.makeDirectory(path) }
        func remove(_ path: String, isDirectory: Bool) async throws { try await inner.remove(path, isDirectory: isDirectory) }
        func rename(_ from: String, to: String) async throws { try await inner.rename(from, to: to) }
        func setPermissions(_ path: String, _ mode: UInt32) async throws { try await inner.setPermissions(path, mode) }
        func openRead(_ path: String) async throws -> any FileReading { try await inner.openRead(path) }
        func openWrite(_ path: String, keepingContent: Bool) async throws -> any FileWriting { try await inner.openWrite(path, keepingContent: keepingContent) }
        func setModified(_ path: String, _ date: Date) async throws { try await inner.setModified(path, date) }
        func readLink(_ path: String) async throws -> String { try await inner.readLink(path) }
        func makeSymlink(at path: String, to target: String) async throws { try await inner.makeSymlink(at: path, to: target) }
    }

    private func move(_ names: [String], from src: String, to dst: String, across: Bool = false,
                      answer: ConflictResolution = ConflictResolution(.replace)) async throws -> TransferSummary {
        var entries: [FileEntry] = []
        for name in names { entries.append(try #require(try await backend.stat(POSIXPath.join(src, name)))) }
        let target: any FileBackend = across ? ElsewhereBackend() : backend
        return try await TransferEngine.run(
            TransferRequest(source: backend, sources: entries, destination: target, destinationDirectory: dst, removesSources: true),
            conflict: { _ in answer }, progress: { _ in })
    }

    @Test("Moving within one place renames: the same file, nothing copied")
    func moveRenames() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/a.txt", [1, 2, 3])
        try write(src + "/dir/b.txt", [4])
        let summary = try await move(["a.txt", "dir"], from: src, to: dst)
        #expect(summary.itemsRenamed == 2 && summary.filesCopied == 0)
        #expect(read(dst + "/a.txt") == [1, 2, 3] && read(dst + "/dir/b.txt") == [4])
        #expect(read(src + "/a.txt") == nil && !FileManager.default.fileExists(atPath: src + "/dir"))
    }

    @Test("Moving between places copies, then deletes what arrived")
    func moveAcross() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/a.txt", [1, 2, 3])
        try write(src + "/dir/sub/b.txt", [4])
        try FileManager.default.createSymbolicLink(atPath: src + "/dir/link", withDestinationPath: "sub")
        let summary = try await move(["a.txt", "dir"], from: src, to: dst, across: true)
        #expect(summary.filesCopied == 2 && summary.linksCopied == 1 && summary.sourcesRemoved == 2 && summary.failures.isEmpty)
        #expect(read(dst + "/a.txt") == [1, 2, 3] && read(dst + "/dir/sub/b.txt") == [4])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dst + "/dir/link") == "sub")
        #expect(read(src + "/a.txt") == nil && !FileManager.default.fileExists(atPath: src + "/dir"))
    }

    @Test("A file skipped at a clash stays where it was; the others still move")
    func moveKeepsWhatWasSkipped() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/a.txt", [1]); try write(src + "/b.txt", [2])
        try write(dst + "/a.txt", [9])
        let summary = try await move(["a.txt", "b.txt"], from: src, to: dst, across: true, answer: ConflictResolution(.skip))
        #expect(summary.skippedExisting == 1 && summary.sourcesRemoved == 1)
        #expect(read(src + "/a.txt") == [1] && read(dst + "/a.txt") == [9])
        #expect(read(src + "/b.txt") == nil && read(dst + "/b.txt") == [2])
    }

    @Test("A folder with a skipped file inside is not deleted")
    func moveKeepsAFolderThatIsNotWhole() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/dir/keep.txt", [1]); try write(src + "/dir/go.txt", [2])
        try write(dst + "/dir/keep.txt", [9])
        let summary = try await move(["dir"], from: src, to: dst, across: true, answer: ConflictResolution(.skip))
        #expect(summary.sourcesRemoved == 0)
        #expect(read(src + "/dir/keep.txt") == [1] && read(src + "/dir/go.txt") == [2])
        #expect(read(dst + "/dir/go.txt") == [2])
    }

    @Test("A name taken at the destination is a conflict even within one place")
    func moveClash() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/a.txt", [1]); try write(dst + "/a.txt", [9])
        let summary = try await move(["a.txt"], from: src, to: dst, answer: ConflictResolution(.replace))
        #expect(summary.itemsRenamed == 0 && summary.sourcesRemoved == 1)
        #expect(read(dst + "/a.txt") == [1] && read(src + "/a.txt") == nil)
    }

    @Test("A folder cannot be moved into itself, and a move to where it is does nothing")
    func moveGuards() async throws {
        let src = try makeRoot()
        try write(src + "/dir/inner/x.txt", [1])
        await #expect(throws: TransferError.self) { _ = try await move(["dir"], from: src, to: src + "/dir/inner") }
        let summary = try await move(["dir"], from: src, to: src)
        #expect(summary.itemsRenamed == 0 && read(src + "/dir/inner/x.txt") == [1])
    }

    @Test("Ownership is copied when asked, and a refusal is counted without failing the copy")
    func ownership() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/a.txt", [1]); try write(src + "/dir/b.txt", [2])
        var entries: [FileEntry] = []
        for name in ["a.txt", "dir"] { entries.append(try #require(try await backend.stat(src + "/" + name))) }
        #expect(entries.allSatisfy { $0.uid != nil && $0.gid != nil })

        // The owner it already has can always be set: nothing to count.
        let same = try await TransferEngine.run(
            TransferRequest(source: backend, sources: entries, destination: backend, destinationDirectory: dst, copiesOwnership: true),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(same.ownerNotSet == 0 && same.filesCopied == 2)

        // Another user's id (root's) cannot be given away to by an ordinary user: counted, and the copy is whole.
        let other = try makeRoot()
        let asRoot = entries.map { var e = $0; e.uid = 0; return e }
        let refused = try await TransferEngine.run(
            TransferRequest(source: backend, sources: asRoot, destination: backend, destinationDirectory: other, copiesOwnership: true),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        if getuid() != 0 {
            #expect(refused.ownerNotSet == 2 && refused.failures.isEmpty)   // a.txt and dir; dir/b.txt is read from disk with its real owner
        }
        #expect(read(other + "/a.txt") == [1] && read(other + "/dir/b.txt") == [2])

        // Not asked for: nothing is attempted.
        let plain = try makeRoot()
        let none = try await TransferEngine.run(
            TransferRequest(source: backend, sources: asRoot, destination: backend, destinationDirectory: plain),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(none.ownerNotSet == 0)
    }

    @Test("A file that cannot be read is reported and the rest carry on")
    func failureIsolated() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/a", [1]); try write(src + "/b", [2])
        try await backend.setPermissions(src + "/a", 0)
        defer { chmod(src + "/a", 0o644) }
        let summary = try await copy(["a", "b"], from: src, to: dst)
        #expect(summary.failures.count == 1 && summary.failures[0].path.hasSuffix("/a"))
        #expect(read(dst + "/b") == [2] && read(dst + "/a") == nil)
    }

    @Test("A folder where a file is expected is an error, not an overwrite")
    func mismatch() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/x", [1]); try FileManager.default.createDirectory(atPath: dst + "/x", withIntermediateDirectories: true)
        await #expect(throws: TransferError.typeMismatch("x")) { _ = try await self.copy(["x"], from: src, to: dst) }
    }

    @Test("Progress ends at the total")
    func progress() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/a", [UInt8](repeating: 1, count: 70_000))
        let entry = try #require(try await backend.stat(src + "/a"))
        let last = Latest()
        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.replace) }, progress: { last.set($0) })
        #expect(last.value.bytesDone == 70_000 && last.value.bytesTotal == 70_000 && last.value.filesDone == 1)
        #expect(last.value.fraction == 1)
    }

    @Test("A finished copy leaves no partial file and keeps the modification time")
    func tidyAndDated() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/f", [1, 2, 3])
        try await backend.setModified(src + "/f", Date(timeIntervalSince1970: 1_000_000_000))
        _ = try await copy(["f"], from: src, to: dst)
        #expect(read(dst + "/f") == [1, 2, 3])
        #expect(!FileManager.default.fileExists(atPath: dst + "/f" + TransferEngine.partialSuffix))
        #expect(try await backend.stat(dst + "/f")?.modified == Date(timeIntervalSince1970: 1_000_000_000))
    }

    private func partialScenario() throws -> (src: String, dst: String, bytes: [UInt8], have: Int) {
        let src = try makeRoot(), dst = try makeRoot()
        let bytes = (0..<(32 * 1024 * 6)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ $0 >> 7) }
        try write(src + "/f.bin", bytes)
        // A stopped copy: the first part of the source is there.
        let have = 32 * 1024 * 2
        try write(dst + "/f.bin" + TransferEngine.partialSuffix, Array(bytes.prefix(have)))
        return (src, dst, bytes, have)
    }

    @Test("Resuming carries on after the bytes already there")
    func resume() async throws {
        let (src, dst, bytes, have) = try partialScenario()
        let questions = Questions()
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { c in questions.add(c); return ConflictResolution(.resume) }, progress: { _ in })
        let result = try #require(read(dst + "/f.bin"))
        #expect(result == bytes)
        #expect(questions.all.count == 1 && questions.all[0].partialSize == UInt64(have))
        #expect(!FileManager.default.fileExists(atPath: dst + "/f.bin" + TransferEngine.partialSuffix))
    }

    /// The engine must have carried on from the partial file, not copied it again: a marker in the middle of the
    /// partial file (which the check does not read) survives only if the first `have` bytes were left alone.
    @Test("Resuming keeps the bytes that were there")
    func resumeKeepsThem() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        let bytes = (0..<(32 * 1024 * 20)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ $0 >> 7) }
        try write(src + "/f.bin", bytes)
        let have = 400 * 1024
        var partial = Array(bytes.prefix(have)); partial[have / 2] ^= 0xFF   // in the middle: not one of the ends that are compared
        try write(dst + "/f.bin" + TransferEngine.partialSuffix, partial)
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        let summary = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.resume) }, progress: { _ in })
        #expect(summary.resumeRestarted == 0)
        let result = try #require(read(dst + "/f.bin"))
        #expect(Array(result.prefix(have)) == partial && Array(result.dropFirst(have)) == Array(bytes.dropFirst(have)))
    }

    @Test("A source that changed since the interrupted copy is copied again, not spliced")
    func resumeAfterTheSourceChanged() async throws {
        let (src, dst, bytes, _) = try partialScenario()
        var changed = bytes; changed[10] ^= 0xFF; changed[bytes.count - 1] ^= 0xFF
        try write(src + "/f.bin", changed)
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        let summary = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.resume) }, progress: { _ in })
        #expect(summary.resumeRestarted == 1 && summary.filesCopied == 1)
        #expect(read(dst + "/f.bin") == changed)
    }

    @Test("A change near the end of what was copied is caught too")
    func resumeAfterTheTailChanged() async throws {
        let (src, dst, bytes, have) = try partialScenario()
        var changed = bytes; changed[have - 5] ^= 0xFF
        try write(src + "/f.bin", changed)
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        let summary = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.resume) }, progress: { _ in })
        #expect(summary.resumeRestarted == 1 && read(dst + "/f.bin") == changed)
    }

    @Test("Starting over ignores the partial file")
    func startOver() async throws {
        let (src, dst, bytes, _) = try partialScenario()
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
        #expect(read(dst + "/f.bin") == bytes)
    }

    @Test("Skipping a partial copy leaves it as it was")
    func skipPartial() async throws {
        let (src, dst, _, have) = try partialScenario()
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        let summary = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.skip) }, progress: { _ in })
        #expect(summary.filesCopied == 0 && summary.skippedExisting == 1)
        #expect(read(dst + "/f.bin" + TransferEngine.partialSuffix)?.count == have && read(dst + "/f.bin") == nil)
    }

    @Test("A partial file as big as the source is not offered for resuming")
    func staleLargePartial() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        try write(src + "/f", [1, 2]); try write(dst + "/f" + TransferEngine.partialSuffix, [9, 9, 9])
        let questions = Questions()
        let entry = try #require(try await backend.stat(src + "/f"))
        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { c in questions.add(c); return ConflictResolution(.skip) }, progress: { _ in })
        #expect(questions.all.isEmpty && read(dst + "/f") == [1, 2])
    }

    @Test("Cancelling between windows keeps a partial file that a later copy can resume")
    func cancelKeepsPartial() async throws {
        let src = try makeRoot(), dst = try makeRoot()
        let bytes = (0..<(32 * 1024 * 40)).map { UInt8(truncatingIfNeeded: $0 &* 5 &+ $0 >> 6) }
        try write(src + "/f.bin", bytes)
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        let box = TaskBox()
        let task = Task {
            try await TransferEngine.run(
                TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
                conflict: { _ in ConflictResolution(.replace) },
                progress: { p in if p.bytesDone > 0 { box.cancel() } })
        }
        box.set(task)
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let partial = dst + "/f.bin" + TransferEngine.partialSuffix
        let have = try #require(read(partial)).count
        #expect(have > 0 && have < bytes.count && read(dst + "/f.bin") == nil)
        #expect(read(partial) == Array(bytes.prefix(have)), "the partial file is not a prefix of the source")

        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.resume) }, progress: { _ in })
        #expect(read(dst + "/f.bin") == bytes)
    }

    @Test("Speed is smoothed and the time left is held back until there is data behind it")
    func rate() {
        let t0 = Date(timeIntervalSince1970: 0)
        var rate = TransferRate()
        rate.add(transferred: 0, at: t0)
        rate.add(transferred: 1_000, at: t0.addingTimeInterval(0.1))      // too soon: ignored
        #expect(rate.bytesPerSecond == 0)
        rate.add(transferred: 500_000, at: t0.addingTimeInterval(0.5))
        #expect(rate.bytesPerSecond == 1_000_000)
        #expect(rate.secondsRemaining(bytesLeft: 1_000_000, now: t0.addingTimeInterval(0.5)) == nil, "offered before a second of data")
        rate.add(transferred: 1_500_000, at: t0.addingTimeInterval(1.0))  // 2 MB/s instant
        #expect(abs(rate.bytesPerSecond - 1_300_000) < 1)
        #expect(abs((rate.secondsRemaining(bytesLeft: 2_600_000, now: t0.addingTimeInterval(1.0)) ?? 0) - 2) < 0.01)
    }

    @Test("Times read naturally")
    func describing() {
        #expect(TransferRate.describe(seconds: 0.2) == "1 s")
        #expect(TransferRate.describe(seconds: 8) == "8 s")
        #expect(TransferRate.describe(seconds: 65) == "1 min 05 s")
        #expect(TransferRate.describe(seconds: 7_380) == "2 h 03 min")
    }

    @Test("A resumed file's skipped bytes are reported so they are not counted as speed")
    func resumedBytesReported() async throws {
        let (src, dst, _, have) = try partialScenario()
        let entry = try #require(try await backend.stat(src + "/f.bin"))
        let last = Latest()
        _ = try await TransferEngine.run(
            TransferRequest(source: backend, sources: [entry], destination: backend, destinationDirectory: dst),
            conflict: { _ in ConflictResolution(.resume) }, progress: { last.set($0) })
        #expect(last.value.bytesResumed == UInt64(have) && last.value.bytesDone == last.value.bytesTotal)
    }

    @Test("Paths: join, parent, name and copy names")
    func paths() {
        #expect(POSIXPath.join("/a", "b") == "/a/b" && POSIXPath.join("/", "b") == "/b")
        #expect(POSIXPath.parent("/a/b") == "/a" && POSIXPath.parent("/a") == "/" && POSIXPath.parent("a") == ".")
        #expect(POSIXPath.name("/a/b/") == "b" && POSIXPath.name("/") == "/")
        #expect(POSIXPath.copyName(for: "r.txt", avoiding: []) == "r (copy).txt")
        #expect(POSIXPath.copyName(for: "r.txt", avoiding: ["r (copy).txt"]) == "r (copy 2).txt")
        #expect(POSIXPath.copyName(for: "Makefile", avoiding: []) == "Makefile (copy)")
    }

    @Test("removeTree deletes a folder and its contents")
    func removeTree() async throws {
        let root = try makeRoot()
        try write(root + "/d/a", [1]); try write(root + "/d/s/b", [2])
        try await FileOperations.removeTree(backend, try #require(try await backend.stat(root + "/d")))
        #expect(!FileManager.default.fileExists(atPath: root + "/d"))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

private final class Latest: @unchecked Sendable {
    private let lock = NSLock(); private var latest = TransferProgress()
    func set(_ p: TransferProgress) { lock.withLock { latest = p } }
    var value: TransferProgress { lock.withLock { latest } }
}

private final class Questions: @unchecked Sendable {
    private let lock = NSLock(); private var list: [TransferConflict] = []
    func add(_ c: TransferConflict) { lock.withLock { list.append(c) } }
    var all: [TransferConflict] { lock.withLock { list } }
}

private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock(); private var task: Task<TransferSummary, any Error>?; private var wantsCancel = false
    func set(_ t: Task<TransferSummary, any Error>) { lock.withLock { task = t; if wantsCancel { t.cancel() } } }
    func cancel() { lock.withLock { wantsCancel = true; task?.cancel() } }
}
