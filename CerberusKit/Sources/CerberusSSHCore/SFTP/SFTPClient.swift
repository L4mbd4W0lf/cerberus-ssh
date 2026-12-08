import Foundation

/// The byte pipe an SFTP session runs over: an SSH `sftp` subsystem channel in the app, an
/// in-memory pair in tests.
public protocol SFTPTransport: Sendable {
    func send(_ bytes: [UInt8]) async throws
    /// Bytes from the server, in the order they arrived. Ends when the channel closes.
    var incoming: AsyncStream<[UInt8]> { get }
    func close() async
}

/// An SFTP v3 client. Requests are numbered, so any number can be in flight at
/// once and answers may arrive in any order; transfers rely on that to keep a link busy.
public actor SFTPClient {
    /// An open file or directory on the server.
    public struct Handle: Sendable, Hashable { let bytes: [UInt8] }

    /// Reads and writes this size are accepted by every server (OpenSSH's limit is 256 KiB a packet).
    public static let chunkSize = 32 * 1024

    private let transport: any SFTPTransport
    private var nextID: UInt32 = 1
    private var waiting: [UInt32: CheckedContinuation<SFTPResponse, any Error>] = [:]
    private var reader: Task<Void, Never>?
    private var isClosed = false
    public private(set) var serverVersion: UInt32 = 0
    /// The extensions the server announced.
    public private(set) var serverExtensions: [String: String] = [:]
    /// The server can copy a range between two of its own open files (OpenSSH 9.0 and later).
    public var supportsCopyData: Bool { serverExtensions["copy-data"] != nil }

    private init(transport: any SFTPTransport) { self.transport = transport }

    /// Starts a session: sends `INIT` and waits for the server's version.
    ///
    /// A server that accepts the request but is not running an SFTP server (a forced command, say)
    /// never answers, so the wait is bounded: `.noAnswer` after `timeout`.
    public static func start(over transport: any SFTPTransport, timeout: Duration = .seconds(15)) async throws -> SFTPClient {
        let client = SFTPClient(transport: transport)
        do {
            // Not a task group: it would wait for the handshake, which sits in a read that a silent
            // server never ends, and cancelling an AsyncStream read is not guaranteed to wake it.
            let gate = FirstResult()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                Task {
                    do { try await client.handshake(); if gate.claim() { continuation.resume() } }
                    catch { if gate.claim() { continuation.resume(throwing: error) } }
                }
                Task {
                    try? await Task.sleep(for: timeout)
                    if gate.claim() { continuation.resume(throwing: SFTPError.noAnswer) }
                }
            }
        } catch {
            await client.close()
            throw error
        }
        return client
    }

    private func handshake() async throws {
        var framer = SFTPFramer()
        var iterator = transport.incoming.makeAsyncIterator()
        try await transport.send(SFTPPacket.initPacket())

        var first: SFTPResponse?
        var carry: [[UInt8]] = []
        while first == nil {
            guard let chunk = await iterator.next() else { throw SFTPError.closed }
            var packets = try framer.feed(chunk)
            guard !packets.isEmpty else { continue }
            first = try SFTPResponse.decode(packets.removeFirst())
            carry = packets
        }
        guard case .version(let version, let extensions)? = first else { throw SFTPError.malformed("the server did not start with a version") }
        guard version >= 3 else { throw SFTPError.unsupportedVersion(version) }
        // A server may speak a newer version; it will use the one we offered, which is 3.
        serverVersion = min(version, 3)
        serverExtensions = extensions

        for packet in carry { deliver(try SFTPResponse.decode(packet)) }
        let stream = iterator
        reader = Task { [weak self] in
            var iterator = stream
            var framer = framer
            do {
                while let chunk = await iterator.next() {
                    for packet in try framer.feed(chunk) {
                        guard let self else { return }
                        await self.deliver(try SFTPResponse.decode(packet))
                    }
                }
                await self?.fail(SFTPError.closed)
            } catch {
                await self?.fail(error)
            }
        }
    }

    // MARK: Plumbing

    private func deliver(_ response: SFTPResponse) {
        guard let id = response.requestID, let continuation = waiting.removeValue(forKey: id) else { return }
        continuation.resume(returning: response)
    }

    private func fail(_ error: any Error) {
        isClosed = true
        let pending = waiting
        waiting = [:]
        for continuation in pending.values { continuation.resume(throwing: error) }
    }

    /// Ends the session. Anything still waiting fails with `.closed`.
    public func close() async {
        reader?.cancel()
        fail(SFTPError.closed)
        await transport.close()
    }

    private func call(_ request: SFTPRequest) async throws -> SFTPResponse {
        if isClosed { throw SFTPError.closed }
        let id = nextID
        nextID &+= 1
        let packet = SFTPPacket.frame(request.encode(id: id))
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            Task {
                do { try await transport.send(packet) } catch { self.failRequest(id, error) }
            }
        }
    }

    private func failRequest(_ id: UInt32, _ error: any Error) {
        waiting.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func expectOK(_ response: SFTPResponse) throws {
        guard case .status(_, let code, let message) = response else { throw SFTPError.malformed("expected a status") }
        guard code == 0 else { throw Self.error(code, message) }
    }

    private static func error(_ code: UInt32, _ message: String) -> SFTPError {
        .status(SFTPStatusCode(rawValue: code) ?? .failure, message)
    }

    // MARK: Operations

    /// The server's canonical form of `path` ("." is the home directory).
    public func realpath(_ path: String) async throws -> String {
        switch try await call(.realpath(path: path)) {
        case .name(_, let entries): if let first = entries.first { return first.filename }; throw SFTPError.malformed("empty name list")
        case .status(_, let code, let message): throw Self.error(code, message)
        default: throw SFTPError.malformed("unexpected answer to realpath")
        }
    }

    public func stat(_ path: String, followLinks: Bool = true) async throws -> SFTPAttributes {
        try attributes(from: try await call(followLinks ? .stat(path: path) : .lstat(path: path)))
    }

    public func fstat(_ handle: Handle) async throws -> SFTPAttributes {
        try attributes(from: try await call(.fstat(handle: handle.bytes)))
    }

    private func attributes(from response: SFTPResponse) throws -> SFTPAttributes {
        switch response {
        case .attributes(_, let attrs): return attrs
        case .status(_, let code, let message): throw Self.error(code, message)
        default: throw SFTPError.malformed("expected attributes")
        }
    }

    /// Every entry of a directory except `.` and `..`, in the order the server gives them.
    public func listDirectory(_ path: String) async throws -> [SFTPNameEntry] {
        let handle = try await openHandle(.opendir(path: path))
        do {
            var entries: [SFTPNameEntry] = []
            while true {
                switch try await call(.readdir(handle: handle.bytes)) {
                case .name(_, let batch): entries += batch.filter { $0.filename != "." && $0.filename != ".." }
                case .status(_, let code, let message):
                    if code == SFTPStatusCode.eof.rawValue { try await closeHandle(handle); return entries }
                    throw Self.error(code, message)
                default: throw SFTPError.malformed("unexpected answer to readdir")
                }
            }
        } catch {
            try? await closeHandle(handle)
            throw error
        }
    }

    public func open(_ path: String, flags: SFTPOpenFlags, attributes: SFTPAttributes = SFTPAttributes()) async throws -> Handle {
        try await openHandle(.open(path: path, flags: flags, attributes: attributes))
    }

    private func openHandle(_ request: SFTPRequest) async throws -> Handle {
        switch try await call(request) {
        case .handle(_, let bytes): return Handle(bytes: bytes)
        case .status(_, let code, let message): throw Self.error(code, message)
        default: throw SFTPError.malformed("expected a handle")
        }
    }

    public func closeHandle(_ handle: Handle) async throws {
        try expectOK(try await call(.close(handle: handle.bytes)))
    }

    /// Up to `length` bytes at `offset`. Fewer than asked means the server chose to; an empty
    /// result means the end of the file.
    public func read(_ handle: Handle, offset: UInt64, length: Int = SFTPClient.chunkSize) async throws -> [UInt8] {
        switch try await call(.read(handle: handle.bytes, offset: offset, length: UInt32(length))) {
        case .data(_, let bytes): return bytes
        case .status(_, let code, let message):
            if code == SFTPStatusCode.eof.rawValue { return [] }
            throw Self.error(code, message)
        default: throw SFTPError.malformed("unexpected answer to read")
        }
    }

    public func write(_ handle: Handle, offset: UInt64, data: [UInt8]) async throws {
        try expectOK(try await call(.write(handle: handle.bytes, offset: offset, data: data)))
    }

    /// Has the server copy `length` bytes (0 = to the end) from one open file to another, with no
    /// data crossing the connection. Needs ``supportsCopyData``.
    public func copyData(from source: Handle, at sourceOffset: UInt64, length: UInt64, to destination: Handle, at destinationOffset: UInt64) async throws {
        try expectOK(try await call(.copyData(readHandle: source.bytes, readOffset: sourceOffset, length: length,
                                              writeHandle: destination.bytes, writeOffset: destinationOffset)))
    }

    public func remove(_ path: String) async throws { try expectOK(try await call(.remove(path: path))) }
    public func removeDirectory(_ path: String) async throws { try expectOK(try await call(.rmdir(path: path))) }

    public func makeDirectory(_ path: String, permissions: UInt32? = nil) async throws {
        try expectOK(try await call(.mkdir(path: path, attributes: SFTPAttributes(permissions: permissions))))
    }

    public func rename(_ from: String, to: String) async throws { try expectOK(try await call(.rename(from: from, to: to))) }

    public func setPermissions(_ path: String, _ permissions: UInt32) async throws {
        try expectOK(try await call(.setstat(path: path, attributes: SFTPAttributes(permissions: permissions))))
    }

    /// Sets the owner and group. The server does it as the user the session signed in as, so this normally needs root.
    public func setOwner(_ path: String, uid: UInt32, gid: UInt32) async throws {
        try expectOK(try await call(.setstat(path: path, attributes: SFTPAttributes(uid: uid, gid: gid))))
    }

    public func setModificationTime(_ path: String, access: UInt32, modify: UInt32) async throws {
        try expectOK(try await call(.setstat(path: path, attributes: SFTPAttributes(accessTime: access, modifyTime: modify))))
    }

    public func makeSymlink(at path: String, to target: String) async throws {
        try expectOK(try await call(.symlink(link: path, target: target)))
    }

    public func readLink(_ path: String) async throws -> String {
        switch try await call(.readlink(path: path)) {
        case .name(_, let entries): if let first = entries.first { return first.filename }; throw SFTPError.malformed("empty name list")
        case .status(_, let code, let message): throw Self.error(code, message)
        default: throw SFTPError.malformed("unexpected answer to readlink")
        }
    }
}

/// Lets the first of several racing tasks claim the result.
private final class FirstResult: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func claim() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}
