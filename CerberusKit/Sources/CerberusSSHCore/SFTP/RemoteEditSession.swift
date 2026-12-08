import Foundation

/// A server's file being edited on this Mac: it is fetched to a temporary folder, the person edits that copy in
/// whatever app they like, and each save is sent back. Nothing is sent over a file that changed on the
/// server in the meantime; that is reported and left for the person to decide.
public actor RemoteEditSession {
    public enum State: Sendable, Equatable {
        case downloading
        case watching
        case uploading
        case uploaded(Date)
        /// The server's copy is not the one that was fetched, so the edit was not sent.
        case serverChanged
        case failed(String)
    }

    public nonisolated let name: String
    public nonisolated let remotePath: String
    public nonisolated let localURL: URL
    private let remote: any FileBackend
    private let interval: Duration
    private let onChange: @Sendable (State) -> Void

    public private(set) var state: State = .downloading { didSet { if state != oldValue { onChange(state) } } }

    private struct Stamp: Equatable { var size: UInt64?; var modified: Date? }
    private var remoteBaseline: Stamp?
    private var remoteMode: UInt32?
    private var uploadedStamp: Stamp?
    private var lastSeen: Stamp?
    /// What was on disk when an upload was refused or failed: not tried again until the file changes once more.
    private var heldStamp: Stamp?
    private var watcher: Task<Void, Never>?

    public init(remote: any FileBackend, path: String, interval: Duration = .seconds(1), scratch: URL = FileManager.default.temporaryDirectory,
                onChange: @escaping @Sendable (State) -> Void = { _ in }) {
        self.remote = remote
        self.remotePath = path
        self.name = POSIXPath.name(path)
        self.interval = interval
        self.onChange = onChange
        let folder = scratch.appendingPathComponent("cerberus-edit-\(UUID().uuidString)")
        self.localURL = folder.appendingPathComponent(POSIXPath.name(path))
    }

    /// Fetches the file and starts watching it. Returns when the local copy is there to open.
    public func start() async throws {
        guard let entry = try await remote.stat(remotePath), !entry.isDirectory else {
            throw CocoaError(.fileNoSuchFile)
        }
        let folder = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let local = LocalFileBackend()
        do {
            let summary = try await TransferEngine.run(
                TransferRequest(source: remote, sources: [entry], destination: local, destinationDirectory: folder.path, conflictPolicy: .replace),
                conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
            if let failure = summary.failures.first { throw NSError(domain: "RemoteEdit", code: 1, userInfo: [NSLocalizedDescriptionKey: failure.message]) }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        remoteBaseline = Stamp(size: entry.size, modified: entry.modified)
        remoteMode = entry.mode
        uploadedStamp = stamp()
        lastSeen = uploadedStamp
        state = .watching
        let interval = interval
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                await self.poll()
            }
        }
    }

    private func stamp() -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: localURL.path) else { return nil }
        return Stamp(size: (attributes[.size] as? NSNumber)?.uint64Value, modified: attributes[.modificationDate] as? Date)
    }

    /// One look at the local copy. A change is sent once it has held still for a look, so a save in several steps goes
    /// up once, whole.
    func poll() async {
        switch state {
        case .downloading, .uploading: return
        default: break
        }
        guard let now = stamp() else { return }   // an editor that saves by replacing the file leaves a gap
        if now == uploadedStamp { lastSeen = now; return }
        if now != lastSeen { lastSeen = now; return }
        if now == heldStamp { return }
        await upload(force: false)
    }

    /// Sends the local copy over the server's, even though the server's changed.
    public func uploadAnyway() async { await upload(force: true) }

    private func upload(force: Bool) async {
        guard let sent = stamp() else { return }
        state = .uploading
        do {
            if !force {
                let current = try await remote.stat(remotePath)
                if current == nil || Stamp(size: current?.size, modified: current?.modified) != remoteBaseline {
                    heldStamp = sent
                    state = .serverChanged
                    return
                }
            }
            let local = LocalFileBackend()
            guard let entry = try await local.stat(localURL.path) else { throw CocoaError(.fileNoSuchFile) }
            let summary = try await TransferEngine.run(
                TransferRequest(source: local, sources: [entry], destination: remote,
                                destinationDirectory: POSIXPath.parent(remotePath), conflictPolicy: .replace),
                conflict: { _ in ConflictResolution(.replace) }, progress: { _ in })
            if let failure = summary.failures.first { throw NSError(domain: "RemoteEdit", code: 2, userInfo: [NSLocalizedDescriptionKey: failure.message]) }
            // An editor that saves by making a new file has given it default permissions: put the old ones back.
            if let remoteMode { try? await remote.setPermissions(remotePath, remoteMode) }
            let after = try await remote.stat(remotePath)
            remoteBaseline = Stamp(size: after?.size, modified: after?.modified)
            uploadedStamp = sent
            heldStamp = nil
            state = .uploaded(Date())
        } catch {
            heldStamp = sent
            state = .failed(error.localizedDescription)
        }
    }

    /// Whether the local copy has something the server does not.
    public var hasUnsentChanges: Bool {
        guard let now = stamp() else { return false }
        return now != uploadedStamp
    }

    /// Stops watching. A last save that was not sent yet is sent now, unless the server's copy changed; if it still
    /// is not on the server, the local copy is kept and its location returned.
    @discardableResult
    public func finish() async -> URL? {
        watcher?.cancel()
        watcher = nil
        if state != .downloading, hasUnsentChanges, state != .serverChanged { await upload(force: false) }
        if hasUnsentChanges { return localURL }
        try? FileManager.default.removeItem(at: localURL.deletingLastPathComponent())
        return nil
    }
}
