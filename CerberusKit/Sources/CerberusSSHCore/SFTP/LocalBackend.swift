import Foundation
import Darwin

/// This Mac's disk, read and written with plain POSIX calls (so chunks at any offset are safe
/// from several tasks at once).
public struct LocalFileBackend: FileBackend {
    private let homeFolder: String?
    private let name: String

    /// `home` and `name` let a test stand a folder in for a server.
    public init(home: String? = nil, name: String = "This Mac") { homeFolder = home; self.name = name }

    public var displayName: String { name }
    public var isRemote: Bool { false }

    public func home() async throws -> String { homeFolder ?? NSHomeDirectory() }

    private static func entry(at path: String, name: String) -> FileEntry? {
        var info = Darwin.stat()
        guard Darwin.lstat(path, &info) == 0 else { return nil }
        let isLink = info.st_mode & S_IFMT == S_IFLNK
        var isDirectory = info.st_mode & S_IFMT == S_IFDIR
        var target = info
        if isLink, followedStat(path, &target) == 0 { isDirectory = target.st_mode & S_IFMT == S_IFDIR }
        return FileEntry(
            name: name, path: path, isDirectory: isDirectory, isSymlink: isLink,
            size: isDirectory ? nil : UInt64(max(0, isLink ? target.st_size : info.st_size)),
            modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)),
            mode: UInt32(info.st_mode) & 0o7777, uid: UInt32(info.st_uid), gid: UInt32(info.st_gid)
        )
    }

    private static func failure(_ path: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
            NSLocalizedDescriptionKey: "\(String(cString: strerror(errno))): \(path)",
        ])
    }

    public func list(_ path: String) async throws -> [FileEntry] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            throw Self.failure(path)
        }
        return names.compactMap { Self.entry(at: POSIXPath.join(path, $0), name: $0) }
    }

    public func stat(_ path: String) async throws -> FileEntry? { Self.entry(at: path, name: POSIXPath.name(path)) }

    public func makeDirectory(_ path: String) async throws {
        guard mkdir(path, 0o755) == 0 else { throw Self.failure(path) }
    }

    public func remove(_ path: String, isDirectory: Bool) async throws {
        guard (isDirectory ? rmdir(path) : unlink(path)) == 0 else { throw Self.failure(path) }
    }

    public func rename(_ from: String, to: String) async throws {
        guard Darwin.rename(from, to) == 0 else { throw Self.failure(from) }
    }

    public func setPermissions(_ path: String, _ mode: UInt32) async throws {
        guard chmod(path, mode_t(mode)) == 0 else { throw Self.failure(path) }
    }

    public func openRead(_ path: String) async throws -> any FileReading {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw Self.failure(path) }
        return LocalDescriptor(fd: fd)
    }

    public func setModified(_ path: String, _ date: Date) async throws {
        let seconds = Int(date.timeIntervalSince1970)
        var times = [timeval(tv_sec: seconds, tv_usec: 0), timeval(tv_sec: seconds, tv_usec: 0)]
        guard utimes(path, &times) == 0 else { throw Self.failure(path) }
    }

    public func readLink(_ path: String) async throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count >= 0 else { throw Self.failure(path) }
        return String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func makeSymlink(at path: String, to target: String) async throws {
        guard symlink(target, path) == 0 else { throw Self.failure(path) }
    }

    public func setOwner(_ path: String, uid: UInt32, gid: UInt32) async throws {
        guard lchown(path, uid_t(uid), gid_t(gid)) == 0 else { throw Self.failure(path) }
    }

    public func sameLocation(as other: any FileBackend) -> Bool { other is LocalFileBackend }

    public func openWrite(_ path: String, keepingContent: Bool) async throws -> any FileWriting {
        let fd = open(path, O_WRONLY | O_CREAT | (keepingContent ? 0 : O_TRUNC), 0o644)
        guard fd >= 0 else { throw Self.failure(path) }
        return LocalDescriptor(fd: fd)
    }
}

private final class LocalDescriptor: FileReading, FileWriting, @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var isOpen = true

    init(fd: Int32) { self.fd = fd }
    deinit { if isOpen { Darwin.close(fd) } }

    func read(offset: UInt64, length: Int) async throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: length)
        let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, off_t(offset)) }
        guard count >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return Array(buffer.prefix(count))
    }

    func write(offset: UInt64, data: [UInt8]) async throws {
        var done = 0
        while done < data.count {
            let wrote = data.withUnsafeBytes { pwrite(fd, $0.baseAddress! + done, data.count - done, off_t(offset) + off_t(done)) }
            guard wrote > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            done += wrote
        }
    }

    private func shut() { lock.withLock { if isOpen { isOpen = false; Darwin.close(fd) } } }
    func close() async { shut() }
    func finish() async throws { shut() }
    func abandon() async { shut() }
}

/// `stat(2)` by name; inside `LocalFileBackend` the name means its own `stat` method.
private func followedStat(_ path: String, _ info: inout stat) -> Int32 { stat(path, &info) }
