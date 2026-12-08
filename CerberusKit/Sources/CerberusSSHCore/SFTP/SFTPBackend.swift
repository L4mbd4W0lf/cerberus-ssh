import Foundation

/// A server's files, over an ``SFTPClient``.
public struct SFTPFileBackend: FileBackend, ServerSideCopying {
    public let displayName: String
    private let client: SFTPClient

    public init(client: SFTPClient, displayName: String) {
        self.client = client
        self.displayName = displayName
    }

    public var isRemote: Bool { true }

    public func canCopy(to other: any FileBackend) async -> Bool {
        guard let other = other as? SFTPFileBackend, other.client === client else { return false }
        return await client.supportsCopyData
    }

    /// The range copied per request, so a big file shows progress and can be cancelled.
    static let serverCopyStep: UInt64 = 16 * 1024 * 1024

    public func copyOnServer(from: String, to: String, size: UInt64, resumeAt: UInt64, progress: (UInt64) -> Void) async throws {
        let source = try await client.open(from, flags: .read)
        let destination: SFTPClient.Handle
        do { destination = try await client.open(to, flags: resumeAt > 0 ? [.write, .create] : [.write, .create, .truncate]) }
        catch { try? await client.closeHandle(source); throw error }
        do {
            var offset = resumeAt
            while offset < size {
                try Task.checkCancellation()
                let length = min(Self.serverCopyStep, size - offset)
                try await client.copyData(from: source, at: offset, length: length, to: destination, at: offset)
                offset += length
                progress(offset)
            }
            try await client.closeHandle(destination)
            try? await client.closeHandle(source)
        } catch {
            try? await client.closeHandle(destination)
            try? await client.closeHandle(source)
            throw error
        }
    }

    public func home() async throws -> String { try await client.realpath(".") }

    private func entry(_ named: SFTPNameEntry, in directory: String) async -> FileEntry {
        let path = POSIXPath.join(directory, named.filename)
        var attrs = named.attributes
        var isDirectory = attrs.isDirectory
        if attrs.isSymlink, let target = try? await client.stat(path) {
            isDirectory = target.isDirectory
            attrs.size = target.size
        }
        return FileEntry(name: named.filename, path: path, isDirectory: isDirectory, isSymlink: attrs.isSymlink,
                         size: isDirectory ? nil : attrs.size, modified: attrs.modificationDate, mode: attrs.mode, uid: attrs.uid, gid: attrs.gid)
    }

    public func list(_ path: String) async throws -> [FileEntry] {
        var entries: [FileEntry] = []
        for named in try await client.listDirectory(path) { entries.append(await entry(named, in: path)) }
        return entries
    }

    public func stat(_ path: String) async throws -> FileEntry? {
        do {
            let attrs = try await client.stat(path, followLinks: false)
            return await entry(SFTPNameEntry(filename: POSIXPath.name(path), longname: "", attributes: attrs), in: POSIXPath.parent(path))
        } catch SFTPError.status(.noSuchFile, _) {
            return nil
        }
    }

    public func makeDirectory(_ path: String) async throws { try await client.makeDirectory(path, permissions: 0o755) }

    public func remove(_ path: String, isDirectory: Bool) async throws {
        isDirectory ? try await client.removeDirectory(path) : try await client.remove(path)
    }

    public func rename(_ from: String, to: String) async throws { try await client.rename(from, to: to) }
    public func setPermissions(_ path: String, _ mode: UInt32) async throws { try await client.setPermissions(path, mode) }

    public func openRead(_ path: String) async throws -> any FileReading {
        SFTPFile(client: client, handle: try await client.open(path, flags: .read))
    }

    public func openWrite(_ path: String, keepingContent: Bool) async throws -> any FileWriting {
        let flags: SFTPOpenFlags = keepingContent ? [.write, .create] : [.write, .create, .truncate]
        return SFTPFile(client: client, handle: try await client.open(path, flags: flags))
    }

    public func setOwner(_ path: String, uid: UInt32, gid: UInt32) async throws { try await client.setOwner(path, uid: uid, gid: gid) }
    public func readLink(_ path: String) async throws -> String { try await client.readLink(path) }
    public func makeSymlink(at path: String, to target: String) async throws { try await client.makeSymlink(at: path, to: target) }

    public func sameLocation(as other: any FileBackend) -> Bool {
        guard let other = other as? SFTPFileBackend else { return false }
        return other.client === client
    }

    public func setModified(_ path: String, _ date: Date) async throws {
        let seconds = UInt32(max(0, min(date.timeIntervalSince1970, Double(UInt32.max))))
        try await client.setModificationTime(path, access: seconds, modify: seconds)
    }
}

private struct SFTPFile: FileReading, FileWriting {
    let client: SFTPClient
    let handle: SFTPClient.Handle

    func read(offset: UInt64, length: Int) async throws -> [UInt8] { try await client.read(handle, offset: offset, length: length) }
    func write(offset: UInt64, data: [UInt8]) async throws { try await client.write(handle, offset: offset, data: data) }
    func close() async { try? await client.closeHandle(handle) }
    func finish() async throws { try await client.closeHandle(handle) }
    func abandon() async { try? await client.closeHandle(handle) }
}
