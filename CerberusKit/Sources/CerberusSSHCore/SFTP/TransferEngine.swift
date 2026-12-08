import Foundation

/// What to copy and where. The two backends may be the same kind or different (Mac to server,
/// server to Mac, server to server): the bytes always pass through this process.
public struct TransferRequest: Sendable {
    public var source: any FileBackend
    public var sources: [FileEntry]
    public var destination: any FileBackend
    public var destinationDirectory: String
    /// An answer to give to every name that is already taken, without asking (a paste into the folder the files came
    /// from keeps both, as Finder does).
    public var conflictPolicy: ConflictChoice?
    /// A move: what was copied is deleted from the source afterwards, and only what was copied whole. Within one
    /// place (the same Mac, the same server) it is a rename and nothing is copied.
    public var removesSources: Bool
    /// Give each file and folder the owner and group it had (numbers, as the source says them). It only means something
    /// between places that share their users, and usually needs root at the destination; where it cannot be done the
    /// copy still happens and the item is counted in ``TransferSummary/ownerNotSet``. Links are left out.
    public var copiesOwnership: Bool

    public init(source: any FileBackend, sources: [FileEntry], destination: any FileBackend, destinationDirectory: String,
                conflictPolicy: ConflictChoice? = nil, removesSources: Bool = false, copiesOwnership: Bool = false) {
        self.source = source; self.sources = sources; self.destination = destination; self.destinationDirectory = destinationDirectory
        self.conflictPolicy = conflictPolicy; self.removesSources = removesSources; self.copiesOwnership = copiesOwnership
    }
}

/// A name that is already taken at the destination.
public struct TransferConflict: Sendable {
    public var name: String
    public var sourceSize: UInt64?
    public var existingSize: UInt64?
    public var existingModified: Date?
    /// Set when the question is about an interrupted copy rather than a finished file: how much of
    /// it is already at the destination. The answers are then `.resume`, `.replace` (start over),
    /// `.skip` and `.cancel`.
    public var partialSize: UInt64?
}

public enum ConflictChoice: Sendable { case replace, skip, keepBoth, resume, cancel }

public struct ConflictResolution: Sendable {
    public var choice: ConflictChoice
    /// Use this answer for every later clash in the same transfer.
    public var applyToAll: Bool
    public init(_ choice: ConflictChoice, applyToAll: Bool = false) { self.choice = choice; self.applyToAll = applyToAll }
}

public struct TransferProgress: Sendable, Equatable {
    public var bytesDone: UInt64 = 0
    public var bytesTotal: UInt64 = 0
    /// Part of `bytesDone` that was already at the destination (a resumed file), so it is not counted as speed.
    public var bytesResumed: UInt64 = 0
    public var filesDone = 0
    public var filesTotal = 0
    public var currentName = ""

    public init() {}

    public var fraction: Double { bytesTotal == 0 ? (filesTotal == 0 ? 0 : Double(filesDone) / Double(filesTotal)) : min(1, Double(bytesDone) / Double(bytesTotal)) }
}

public struct TransferSummary: Sendable, Equatable {
    public var filesCopied = 0
    public var bytesCopied: UInt64 = 0
    public var skippedExisting = 0
    /// Links the other side could not hold (it would not read or make one).
    public var skippedLinks = 0
    public var linksCopied = 0
    /// Files whose interrupted copy could not be carried on because what was already there no longer matched the
    /// source (it had changed since): they were copied again from the start.
    public var resumeRestarted = 0
    /// Items whose owner was asked for but could not be set (the destination did not allow it).
    public var ownerNotSet = 0
    /// Items moved by renaming, with no copy.
    public var itemsRenamed = 0
    /// Items deleted from the source after a move copied them.
    public var sourcesRemoved = 0
    /// Files that could not be copied, with why. The rest of the transfer carried on.
    public var failures: [Failure] = []

    public struct Failure: Sendable, Equatable { public var path: String; public var message: String }
}

public enum TransferError: Error, Equatable, LocalizedError {
    case typeMismatch(String)
    case intoItself(String)
    public var errorDescription: String? {
        switch self {
        case .intoItself(let name): "\(name) cannot be moved into itself."
        case .typeMismatch(let name): "\(name) is a file in one place and a folder in the other."
        }
    }
}

public enum TransferEngine {
    /// Bytes per read or write.
    static let chunk = 32 * 1024

    /// A file is written under this extra ending and renamed when it is whole, so a name at the
    /// destination is never a half-written file, and an interrupted copy can carry on from its end.
    public static let partialSuffix = ".cerberus-part"

    private struct Ownership: Sendable { var uid: UInt32; var gid: UInt32 }

    private enum Step: Sendable {
        case makeDirectory(path: String, owner: Int, ids: Ownership?)
        case copyFile(from: String, to: String, size: UInt64, mode: UInt32?, modified: Date?, resumeAt: UInt64, replacing: Bool, owner: Int, ids: Ownership?)
        case link(target: String, to: String, replacing: Bool, owner: Int)
    }

    /// Copies `request.sources` into the destination folder, folders and all.
    ///
    /// Clashes are put to `conflict` once per file (or once, if the answer applies to all). A
    /// file that fails is recorded and the transfer carries on; cancelling the task stops it
    /// at the next chunk and removes the file it was part way through.
    public static func run(
        _ request: TransferRequest,
        conflict: @Sendable (TransferConflict) async -> ConflictResolution,
        progress: @Sendable (TransferProgress) -> Void
    ) async throws -> TransferSummary {
        var summary = TransferSummary()
        var sticky: ConflictChoice? = request.conflictPolicy
        var stickyPartial: ConflictChoice?
        var steps: [Step] = []
        // Which of the sources (by position) did not arrive whole: a move leaves those where they are.
        var incomplete: Set<Int> = []
        var owner = 0

        func ownership(of entry: FileEntry) -> Ownership? {
            guard request.copiesOwnership, let uid = entry.uid, let gid = entry.gid else { return nil }
            return Ownership(uid: uid, gid: gid)
        }

        // Plan first, so the totals are known before the first byte moves.
        func plan(_ entry: FileEntry, into directory: String, existing: [String: FileEntry]) async throws {
            try Task.checkCancellation()
            let clash = existing[entry.name]

            if entry.isSymlink {
                // A link is made again at the other side, pointing where it pointed; it is never followed.
                guard let target = try? await request.source.readLink(entry.path) else {
                    summary.skippedLinks += 1; incomplete.insert(owner); return
                }
                var name = entry.name
                var replacing = false
                if let clash {
                    guard !clash.isDirectory || clash.isSymlink else { throw TransferError.typeMismatch(entry.name) }
                    let choice: ConflictChoice
                    if let sticky { choice = sticky } else {
                        let answer = await conflict(TransferConflict(name: entry.name, sourceSize: nil, existingSize: clash.size, existingModified: clash.modified, partialSize: nil))
                        if answer.applyToAll { sticky = answer.choice }
                        choice = answer.choice
                    }
                    switch choice {
                    case .cancel: throw CancellationError()
                    case .skip: summary.skippedExisting += 1; incomplete.insert(owner); return
                    case .replace, .resume: replacing = true
                    case .keepBoth: name = POSIXPath.copyName(for: entry.name, avoiding: Set(existing.keys))
                    }
                }
                steps.append(.link(target: target, to: POSIXPath.join(directory, name), replacing: replacing, owner: owner))
                return
            }

            if entry.isDirectory {
                let target = POSIXPath.join(directory, entry.name)
                var below: [String: FileEntry] = [:]
                if let clash {
                    guard clash.isDirectory else { throw TransferError.typeMismatch(entry.name) }
                    for child in try await request.destination.list(target) { below[child.name] = child }
                } else {
                    steps.append(.makeDirectory(path: target, owner: owner, ids: ownership(of: entry)))
                }
                for child in try await request.source.list(entry.path) { try await plan(child, into: target, existing: below) }
                return
            }

            var name = entry.name
            var replacing = false
            if let clash {
                guard !clash.isDirectory else { throw TransferError.typeMismatch(entry.name) }
                let choice: ConflictChoice
                if let sticky { choice = sticky } else {
                    let answer = await conflict(TransferConflict(name: entry.name, sourceSize: entry.size, existingSize: clash.size, existingModified: clash.modified, partialSize: nil))
                    if answer.applyToAll { sticky = answer.choice }
                    choice = answer.choice
                }
                switch choice {
                case .cancel: throw CancellationError()
                case .skip: summary.skippedExisting += 1; incomplete.insert(owner); return
                case .replace, .resume: replacing = true
                case .keepBoth: name = POSIXPath.copyName(for: entry.name, avoiding: Set(existing.keys))
                }
            }

            // An earlier copy of this file that stopped part way leaves a partial file behind.
            var resumeAt: UInt64 = 0
            if let partial = existing[name + partialSuffix], !partial.isDirectory,
               let have = partial.size, have > 0, have < (entry.size ?? 0) {
                let choice: ConflictChoice
                if let stickyPartial { choice = stickyPartial } else {
                    let answer = await conflict(TransferConflict(name: name, sourceSize: entry.size, existingSize: nil, existingModified: partial.modified, partialSize: have))
                    if answer.applyToAll { stickyPartial = answer.choice }
                    choice = answer.choice
                }
                switch choice {
                case .cancel: throw CancellationError()
                case .skip: summary.skippedExisting += 1; incomplete.insert(owner); return
                case .resume:
                    // Carrying on after bytes of an older version would splice two files into one.
                    if await matchesSource(entry.path, partial: POSIXPath.join(directory, name + partialSuffix), length: have, request: request) {
                        resumeAt = have
                    } else {
                        resumeAt = 0
                        summary.resumeRestarted += 1
                    }
                default: resumeAt = 0
                }
            }
            steps.append(.copyFile(from: entry.path, to: POSIXPath.join(directory, name), size: entry.size ?? 0,
                                   mode: entry.mode, modified: entry.modified, resumeAt: resumeAt, replacing: replacing, owner: owner, ids: ownership(of: entry)))
        }

        var top: [String: FileEntry] = [:]
        for entry in try await request.destination.list(request.destinationDirectory) { top[entry.name] = entry }
        let samePlace = request.source.sameLocation(as: request.destination)
        var removable: [Int: FileEntry] = [:]
        for (index, source) in request.sources.enumerated() {
            owner = index
            if request.removesSources && samePlace {
                // Already where it is going.
                if POSIXPath.parent(source.path) == POSIXPath.parent(POSIXPath.join(request.destinationDirectory, source.name)) { continue }
                if source.isDirectory && !source.isSymlink,
                   request.destinationDirectory == source.path || request.destinationDirectory.hasPrefix(source.path + "/") {
                    throw TransferError.intoItself(source.name)
                }
                // A free name on the same side is a rename: nothing is copied and nothing is lost half way.
                if top[source.name] == nil {
                    do {
                        try await request.destination.rename(source.path, to: POSIXPath.join(request.destinationDirectory, source.name))
                        summary.itemsRenamed += 1
                    } catch {
                        summary.failures.append(.init(path: source.path, message: error.localizedDescription))
                    }
                    top[source.name] = source
                    continue
                }
            }
            try await plan(source, into: request.destinationDirectory, existing: top)
            if request.removesSources { removable[index] = source }
            // A second source with the same name must not be treated as new.
            top[source.name] = top[source.name] ?? source
        }

        var state = TransferProgress()
        for step in steps {
            if case .copyFile(_, _, let size, _, _, _, _, _, _) = step { state.filesTotal += 1; state.bytesTotal += size }
        }
        progress(state)

        for step in steps {
            try Task.checkCancellation()
            switch step {
            case .makeDirectory(let path, let owner, let ids):
                do { try await request.destination.makeDirectory(path) } catch {
                    summary.failures.append(.init(path: path, message: error.localizedDescription))
                    incomplete.insert(owner)
                    continue
                }
                if let ids {
                    do { try await request.destination.setOwner(path, uid: ids.uid, gid: ids.gid) } catch { summary.ownerNotSet += 1 }
                }
            case .link(let target, let to, let replacing, let owner):
                do {
                    if replacing { try await request.destination.remove(to, isDirectory: false) }
                    try await request.destination.makeSymlink(at: to, to: target)
                    summary.linksCopied += 1
                } catch {
                    summary.failures.append(.init(path: to, message: error.localizedDescription))
                    incomplete.insert(owner)
                }
            case .copyFile(let from, let to, let size, let mode, let modified, let resumeAt, let replacing, let owner, let ids):
                state.currentName = POSIXPath.name(to)
                progress(state)
                let before = state.bytesDone
                let partial = to + partialSuffix
                if resumeAt > 0 {
                    state.bytesResumed += resumeAt
                    state.bytesDone = before + resumeAt
                    progress(state)
                }
                do {
                    try await copyFile(from: from, to: partial, size: size, resumeAt: resumeAt, request: request) { copied in
                        state.bytesDone = before + copied
                        progress(state)
                    }
                    // Rename over an existing file is refused by many servers, so clear the way first.
                    if replacing { try await request.destination.remove(to, isDirectory: false) }
                    try await request.destination.rename(partial, to: to)
                    // The owner first: changing it can clear the set-id bits that the permissions then put back.
                    if let ids {
                        do { try await request.destination.setOwner(to, uid: ids.uid, gid: ids.gid) } catch { summary.ownerNotSet += 1 }
                    }
                    if let mode { try? await request.destination.setPermissions(to, mode) }
                    if let modified { try? await request.destination.setModified(to, modified) }
                    summary.filesCopied += 1
                    summary.bytesCopied += size
                } catch is CancellationError {
                    // The partial file stays: the next copy of this file can pick up from it.
                    throw CancellationError()
                } catch {
                    summary.failures.append(.init(path: from, message: error.localizedDescription))
                    incomplete.insert(owner)
                }
                state.bytesDone = before + size
                state.filesDone += 1
                progress(state)
            }
        }

        // A move deletes what arrived whole, and leaves the rest where it was.
        for index in removable.keys.sorted() where !incomplete.contains(index) {
            guard let source = removable[index] else { continue }
            try Task.checkCancellation()
            do {
                try await FileOperations.removeTree(request.source, source)
                summary.sourcesRemoved += 1
            } catch {
                summary.failures.append(.init(path: source.path, message: error.localizedDescription))
            }
        }
        return summary
    }

    /// How much of each end of the partial file is compared with the source before a copy carries on from it.
    static let verifySpan = 64 * 1024

    /// Whether the first and last bytes of the partial file (`length` of them) are the source's own. The middle is not
    /// read: that would cost as much as the copy it saves. A read that fails counts as a mismatch, which only means
    /// the copy starts again.
    private static func matchesSource(_ source: String, partial: String, length: UInt64, request: TransferRequest) async -> Bool {
        guard length > 0 else { return false }
        let span = UInt64(verifySpan)
        let ranges = length <= 2 * span ? [(UInt64(0), length)] : [(UInt64(0), span), (length - span, span)]
        do {
            let theirs = try await request.source.openRead(source)
            let ours: any FileReading
            do { ours = try await request.destination.openRead(partial) } catch { await theirs.close(); throw error }
            defer { Task { await theirs.close(); await ours.close() } }
            for (offset, count) in ranges {
                let a = try await readExactly(theirs, offset: offset, count: Int(count))
                let b = try await readExactly(ours, offset: offset, count: Int(count))
                if a != b || a.count != Int(count) { return false }
            }
            return true
        } catch {
            return false
        }
    }

    private static func readExactly(_ reader: any FileReading, offset: UInt64, count: Int) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        while bytes.count < count {
            let chunk = try await reader.read(offset: offset + UInt64(bytes.count), length: min(chunk, count - bytes.count))
            if chunk.isEmpty { break }
            bytes += chunk
        }
        return bytes
    }

    /// Copies one file a window of chunks at a time: the reads of a window go out together, then
    /// the writes, so a link with latency stays busy instead of waiting on every chunk.
    private static func copyFile(
        from: String, to: String, size: UInt64, resumeAt: UInt64, request: TransferRequest, copied: (UInt64) -> Void
    ) async throws {
        // Within one server the server does the copying and no data crosses the connection.
        if let server = request.source as? any ServerSideCopying, await server.canCopy(to: request.destination) {
            try await server.copyOnServer(from: from, to: to, size: size, resumeAt: resumeAt, progress: { copied($0) })
            return
        }
        let reader = try await request.source.openRead(from)
        let writer: any FileWriting
        do { writer = try await request.destination.openWrite(to, keepingContent: resumeAt > 0) } catch { await reader.close(); throw error }

        let window = !request.source.supportsParallelIO || !request.destination.supportsParallelIO ? 1
            : (request.source.isRemote || request.destination.isRemote) ? 16 : 4
        var offset = resumeAt
        var writeFailed = false
        do {
            var finished = false
            while !finished {
                try Task.checkCancellation()
                let base = offset
                let chunks = try await withThrowingTaskGroup(of: (Int, [UInt8]).self) { group in
                    for index in 0..<window {
                        group.addTask { (index, try await reader.read(offset: base + UInt64(index * chunk), length: chunk)) }
                    }
                    var gathered: [(Int, [UInt8])] = []
                    for try await item in group { gathered.append(item) }
                    return gathered.sorted { $0.0 < $1.0 }.map(\.1)
                }

                // Take chunks only while they are contiguous: a short one means the rest are
                // beyond a gap (or the end) and are read again from where it stopped.
                var accepted: [(UInt64, [UInt8])] = []
                for data in chunks {
                    if data.isEmpty { finished = true; break }
                    accepted.append((offset, data))
                    offset += UInt64(data.count)
                    if data.count < chunk { break }
                }
                do {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for (at, data) in accepted { group.addTask { try await writer.write(offset: at, data: data) } }
                        try await group.waitForAll()
                    }
                } catch {
                    // A write that failed may have left a gap behind later ones, so what is on disk
                    // cannot be trusted as a prefix of the file and must not be resumed from.
                    writeFailed = true
                    throw error
                }
                copied(offset)
            }
            try await writer.finish()
            await reader.close()
        } catch {
            await writer.abandon()
            await reader.close()
            if writeFailed { try? await request.destination.remove(to, isDirectory: false) }
            throw error
        }
    }
}

/// How fast a transfer is going and when it should finish, from the progress it reports.
///
/// Speed is smoothed (an exponential average over samples at least a quarter second apart), so
/// the figure does not jump with every chunk; the time left is not offered until there is a second
/// of data behind it.
public struct TransferRate: Sendable, Equatable {
    private var lastTime: Date?
    private var lastBytes: UInt64 = 0
    private var started: Date?
    public private(set) var bytesPerSecond: Double = 0

    public init() {}

    /// `transferred` counts bytes actually moved (not ones that were already there).
    public mutating func add(transferred: UInt64, at time: Date) {
        guard let lastTime else { self.lastTime = time; lastBytes = transferred; started = time; return }
        let interval = time.timeIntervalSince(lastTime)
        guard interval >= 0.25 else { return }
        let instant = Double(transferred &- min(transferred, lastBytes)) / interval
        bytesPerSecond = bytesPerSecond == 0 ? instant : bytesPerSecond * 0.7 + instant * 0.3
        self.lastTime = time
        lastBytes = transferred
    }

    /// Seconds left for `bytesLeft`, or nil until the speed is known and steady enough to say.
    public func secondsRemaining(bytesLeft: UInt64, now: Date) -> Double? {
        guard bytesPerSecond > 1, let started, now.timeIntervalSince(started) >= 1 else { return nil }
        return Double(bytesLeft) / bytesPerSecond
    }

    /// "8 s", "1 min 05 s", "2 h 03 min".
    public static func describe(seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded(.up)))
        if total < 60 { return "\(total) s" }
        if total < 3600 { return "\(total / 60) min " + String(format: "%02d", total % 60) + " s" }
        return "\(total / 3600) h " + String(format: "%02d", (total % 3600) / 60) + " min"
    }
}
