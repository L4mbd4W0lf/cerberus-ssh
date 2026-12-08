import Foundation

/// One entry in a folder listing, the same for the Mac's disk and for a server.
public struct FileEntry: Sendable, Identifiable, Hashable {
    public var name: String
    public var path: String
    /// True for a folder, and for a link that points at one.
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var size: UInt64?
    public var modified: Date?
    /// Permission bits only (`0o644`).
    public var mode: UInt32?
    /// The numeric owner and group, where the place says them.
    public var uid: UInt32?
    public var gid: UInt32?
    public var id: String { path }

    public init(name: String, path: String, isDirectory: Bool, isSymlink: Bool = false, size: UInt64? = nil, modified: Date? = nil, mode: UInt32? = nil,
                uid: UInt32? = nil, gid: UInt32? = nil) {
        self.name = name; self.path = path; self.isDirectory = isDirectory; self.isSymlink = isSymlink
        self.size = size; self.modified = modified; self.mode = mode; self.uid = uid; self.gid = gid
    }
}

public protocol FileReading: Sendable {
    /// Up to `length` bytes at `offset`; empty at the end of the file.
    func read(offset: UInt64, length: Int) async throws -> [UInt8]
    func close() async
}

public protocol FileWriting: Sendable {
    func write(offset: UInt64, data: [UInt8]) async throws
    /// Closes the file; an error here means the data may not have been stored.
    func finish() async throws
    /// Closes the file after a failure, ignoring any further error.
    func abandon() async
}

/// Where files live: this Mac, or a server over SFTP. The browser and the transfer engine
/// work against this, so a copy is the same code whichever two places are involved.
public protocol FileBackend: Sendable {
    var displayName: String { get }
    /// True for a server; used to size read-ahead.
    var isRemote: Bool { get }
    func home() async throws -> String
    func list(_ path: String) async throws -> [FileEntry]
    /// What is at `path` (a link is not followed), or nil if nothing is.
    func stat(_ path: String) async throws -> FileEntry?
    func makeDirectory(_ path: String) async throws
    func remove(_ path: String, isDirectory: Bool) async throws
    func rename(_ from: String, to: String) async throws
    func setPermissions(_ path: String, _ mode: UInt32) async throws
    func openRead(_ path: String) async throws -> any FileReading
    /// Creates the file; an existing one is emptied, unless `keepingContent` (to carry on after a stop).
    func openWrite(_ path: String, keepingContent: Bool) async throws -> any FileWriting
    func setModified(_ path: String, _ date: Date) async throws
    /// Where the link at `path` points, exactly as it is stored.
    func readLink(_ path: String) async throws -> String
    /// Makes a symbolic link at `path` pointing at `target` (which need not exist).
    func makeSymlink(at path: String, to target: String) async throws
    /// False where reads and writes must come in order, one after another (a pipe, not a file with offsets).
    var supportsParallelIO: Bool { get }
    /// Sets the numeric owner and group of a file or folder (never of what a link points at). Usually needs root.
    func setOwner(_ path: String, uid: UInt32, gid: UInt32) async throws
    /// True when a path means the same place on both, so a move is a rename and no data travels.
    func sameLocation(as other: any FileBackend) -> Bool
}

public extension FileBackend {
    func readLink(_ path: String) async throws -> String { throw FileBackendError.linksNotSupported }
    func makeSymlink(at path: String, to target: String) async throws { throw FileBackendError.linksNotSupported }
    func sameLocation(as other: any FileBackend) -> Bool { false }
    func setOwner(_ path: String, uid: UInt32, gid: UInt32) async throws { throw FileBackendError.ownershipNotSupported }
    var supportsParallelIO: Bool { true }
}

public enum FileBackendError: Error, LocalizedError {
    case linksNotSupported
    case ownershipNotSupported
    public var errorDescription: String? {
        switch self {
        case .linksNotSupported: "Links are not supported here."
        case .ownershipNotSupported: "The owner cannot be set here."
        }
    }
}

/// A backend that can have its server copy a file without the data crossing the connection.
public protocol ServerSideCopying: FileBackend {
    /// True when `other` is the same server over the same session, and it offers the copy.
    func canCopy(to other: any FileBackend) async -> Bool
    /// Copies `from` to `to` (both on this server), from `resumeAt` on, reporting how much is done.
    func copyOnServer(from: String, to: String, size: UInt64, resumeAt: UInt64, progress: (UInt64) -> Void) async throws
}

/// Slash-separated paths, which is what both a Mac and an SFTP server use.
public enum POSIXPath {
    public static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    public static func parent(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let slash = trimmed.lastIndex(of: "/") else { return "." }
        return slash == trimmed.startIndex ? "/" : String(trimmed[..<slash])
    }

    public static func name(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let slash = trimmed.lastIndex(of: "/") else { return trimmed }
        let tail = trimmed[trimmed.index(after: slash)...]
        return tail.isEmpty ? "/" : String(tail)
    }

    /// `report.txt` becomes `report (copy).txt`, then `report (copy 2).txt`, skipping `taken`.
    public static func copyName(for name: String, avoiding taken: Set<String>) -> String {
        let url = name as NSString
        let ext = url.pathExtension
        let stem = ext.isEmpty ? name : url.deletingPathExtension
        func make(_ suffix: String) -> String { ext.isEmpty ? stem + suffix : stem + suffix + "." + ext }
        var candidate = make(" (copy)")
        var n = 2
        while taken.contains(candidate) { candidate = make(" (copy \(n))"); n += 1 }
        return candidate
    }
}

/// Folder-level operations built from the primitives.
public enum FileOperations {
    /// Deletes a file, or a folder and everything in it. Links are removed, never followed.
    public static func removeTree(_ backend: any FileBackend, _ entry: FileEntry) async throws {
        if entry.isDirectory && !entry.isSymlink {
            for child in try await backend.list(entry.path) { try await removeTree(backend, child) }
            try await backend.remove(entry.path, isDirectory: true)
        } else {
            try await backend.remove(entry.path, isDirectory: false)
        }
    }
}
