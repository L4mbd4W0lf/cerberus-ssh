import Foundation

/// SFTP protocol version 3 (draft-ietf-secsh-filexfer-02), the version every server speaks.
/// This file is the wire format only: no I/O, so every packet can be tested as plain bytes.

public enum SFTPError: Error, Equatable, Sendable {
    /// The server answered a request with a status other than OK.
    case status(SFTPStatusCode, String)
    /// A packet that cannot be read, or one that breaks the protocol.
    case malformed(String)
    /// The channel closed (or the connection dropped) before the request was answered.
    case closed
    case unsupportedVersion(UInt32)
    /// The server accepted the request for SFTP but never started speaking it.
    case noAnswer
}

extension SFTPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .status(let code, let message):
            let text = message.isEmpty ? code.summary : message
            return text
        case .malformed(let what): return "The server sent something SFTP cannot read (\(what))."
        case .closed: return "The SFTP connection closed."
        case .noAnswer: return "The server did not answer as an SFTP server. SFTP may be switched off for this account, or a forced command may be running instead."
        case .unsupportedVersion(let version): return "The server speaks SFTP version \(version), which is not supported."
        }
    }
}

public enum SFTPStatusCode: UInt32, Sendable {
    case ok = 0, eof, noSuchFile, permissionDenied, failure, badMessage, noConnection, connectionLost, opUnsupported

    var summary: String {
        switch self {
        case .ok: "OK"
        case .eof: "End of file"
        case .noSuchFile: "No such file or directory"
        case .permissionDenied: "Permission denied"
        case .failure: "The server could not do that"
        case .badMessage: "The server did not understand the request"
        case .noConnection: "No connection"
        case .connectionLost: "Connection lost"
        case .opUnsupported: "The server does not support that"
        }
    }
}

public struct SFTPOpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let read = SFTPOpenFlags(rawValue: 0x01)
    public static let write = SFTPOpenFlags(rawValue: 0x02)
    public static let append = SFTPOpenFlags(rawValue: 0x04)
    public static let create = SFTPOpenFlags(rawValue: 0x08)
    public static let truncate = SFTPOpenFlags(rawValue: 0x10)
    public static let exclusive = SFTPOpenFlags(rawValue: 0x20)
}

public struct SFTPAttributes: Sendable, Equatable {
    public var size: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?
    public var permissions: UInt32?
    public var accessTime: UInt32?
    public var modifyTime: UInt32?

    public init(size: UInt64? = nil, uid: UInt32? = nil, gid: UInt32? = nil, permissions: UInt32? = nil,
                accessTime: UInt32? = nil, modifyTime: UInt32? = nil) {
        self.size = size; self.uid = uid; self.gid = gid; self.permissions = permissions
        self.accessTime = accessTime; self.modifyTime = modifyTime
    }

    private static let typeMask: UInt32 = 0o170000
    public var isDirectory: Bool { permissions.map { $0 & Self.typeMask == 0o040000 } ?? false }
    public var isSymlink: Bool { permissions.map { $0 & Self.typeMask == 0o120000 } ?? false }
    public var isRegularFile: Bool { permissions.map { $0 & Self.typeMask == 0o100000 } ?? false }
    /// The permission bits only (`0o755`), without the file type.
    public var mode: UInt32? { permissions.map { $0 & 0o7777 } }
    public var modificationDate: Date? { modifyTime.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}

public struct SFTPNameEntry: Sendable, Equatable {
    public var filename: String
    /// An `ls -l` style line some servers fill in; not relied on.
    public var longname: String
    public var attributes: SFTPAttributes
}

// MARK: Reading and writing primitives

struct SFTPWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ value: UInt8) { bytes.append(value) }
    mutating func u32(_ value: UInt32) { for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((value >> UInt32(shift)) & 0xff)) } }
    mutating func u64(_ value: UInt64) { for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((value >> UInt64(shift)) & 0xff)) } }
    mutating func string(_ value: [UInt8]) { u32(UInt32(value.count)); bytes += value }
    mutating func string(_ value: String) { string(Array(value.utf8)) }

    mutating func attributes(_ attrs: SFTPAttributes) {
        var flags: UInt32 = 0
        if attrs.size != nil { flags |= 0x1 }
        if attrs.uid != nil && attrs.gid != nil { flags |= 0x2 }
        if attrs.permissions != nil { flags |= 0x4 }
        if attrs.accessTime != nil && attrs.modifyTime != nil { flags |= 0x8 }
        u32(flags)
        if let size = attrs.size { u64(size) }
        if let uid = attrs.uid, let gid = attrs.gid { u32(uid); u32(gid) }
        if let permissions = attrs.permissions { u32(permissions) }
        if let access = attrs.accessTime, let modify = attrs.modifyTime { u32(access); u32(modify) }
    }
}

struct SFTPReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { offset >= bytes.count }
    var remaining: Int { bytes.count - offset }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, remaining >= count else { throw SFTPError.malformed("packet ends early") }
        defer { offset += count }
        return bytes[offset..<offset + count]
    }

    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u32() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func stringBytes() throws -> [UInt8] { Array(try take(Int(try u32()))) }
    /// Names are UTF-8 by convention; anything else is shown lossily rather than refused.
    mutating func string() throws -> String { String(decoding: try stringBytes(), as: UTF8.self) }

    mutating func attributes() throws -> SFTPAttributes {
        let flags = try u32()
        var attrs = SFTPAttributes()
        if flags & 0x1 != 0 { attrs.size = try u64() }
        if flags & 0x2 != 0 { attrs.uid = try u32(); attrs.gid = try u32() }
        if flags & 0x4 != 0 { attrs.permissions = try u32() }
        if flags & 0x8 != 0 { attrs.accessTime = try u32(); attrs.modifyTime = try u32() }
        if flags & 0x8000_0000 != 0 {
            // Extended attributes: counted pairs of strings. Read and ignored.
            for _ in 0..<(try u32()) { _ = try stringBytes(); _ = try stringBytes() }
        }
        return attrs
    }
}

// MARK: Packets

/// A request the client sends. The id is added when it is encoded.
public enum SFTPRequest: Sendable, Equatable {
    case open(path: String, flags: SFTPOpenFlags, attributes: SFTPAttributes)
    case close(handle: [UInt8])
    case read(handle: [UInt8], offset: UInt64, length: UInt32)
    case write(handle: [UInt8], offset: UInt64, data: [UInt8])
    case lstat(path: String)
    case fstat(handle: [UInt8])
    case setstat(path: String, attributes: SFTPAttributes)
    case fsetstat(handle: [UInt8], attributes: SFTPAttributes)
    case opendir(path: String)
    case readdir(handle: [UInt8])
    case remove(path: String)
    case mkdir(path: String, attributes: SFTPAttributes)
    case rmdir(path: String)
    case realpath(path: String)
    case stat(path: String)
    case rename(from: String, to: String)
    case readlink(path: String)
    case symlink(link: String, target: String)
    /// OpenSSH's `copy-data@openssh.com`: the server copies a range between two of its open files.
    /// A length of 0 means to the end of the file.
    case copyData(readHandle: [UInt8], readOffset: UInt64, length: UInt64, writeHandle: [UInt8], writeOffset: UInt64)

    func encode(id: UInt32) -> [UInt8] {
        var w = SFTPWriter()
        func head(_ type: UInt8) { w.u8(type); w.u32(id) }
        switch self {
        case .open(let path, let flags, let attrs): head(3); w.string(path); w.u32(flags.rawValue); w.attributes(attrs)
        case .close(let handle): head(4); w.string(handle)
        case .read(let handle, let offset, let length): head(5); w.string(handle); w.u64(offset); w.u32(length)
        case .write(let handle, let offset, let data): head(6); w.string(handle); w.u64(offset); w.string(data)
        case .lstat(let path): head(7); w.string(path)
        case .fstat(let handle): head(8); w.string(handle)
        case .setstat(let path, let attrs): head(9); w.string(path); w.attributes(attrs)
        case .fsetstat(let handle, let attrs): head(10); w.string(handle); w.attributes(attrs)
        case .opendir(let path): head(11); w.string(path)
        case .readdir(let handle): head(12); w.string(handle)
        case .remove(let path): head(13); w.string(path)
        case .mkdir(let path, let attrs): head(14); w.string(path); w.attributes(attrs)
        case .rmdir(let path): head(15); w.string(path)
        case .realpath(let path): head(16); w.string(path)
        case .stat(let path): head(17); w.string(path)
        case .rename(let from, let to): head(18); w.string(from); w.string(to)
        case .readlink(let path): head(19); w.string(path)
        // The OpenSSH server has the two arguments of SYMLINK the other way round to the draft.
        case .symlink(let link, let target): head(20); w.string(target); w.string(link)
        case .copyData(let readHandle, let readOffset, let length, let writeHandle, let writeOffset):
            head(200); w.string("copy-data"); w.string(readHandle); w.u64(readOffset); w.u64(length); w.string(writeHandle); w.u64(writeOffset)
        }
        return w.bytes
    }
}

/// A packet the server sends.
public enum SFTPResponse: Sendable, Equatable {
    /// The server's version and the extensions it offers (name → version string).
    case version(UInt32, extensions: [String: String])
    case status(id: UInt32, code: UInt32, message: String)
    case handle(id: UInt32, handle: [UInt8])
    case data(id: UInt32, bytes: [UInt8])
    case name(id: UInt32, entries: [SFTPNameEntry])
    case attributes(id: UInt32, SFTPAttributes)

    /// The id of the request this answers; nil for the version packet.
    var requestID: UInt32? {
        switch self {
        case .version: nil
        case .status(let id, _, _), .handle(let id, _), .data(let id, _), .name(let id, _), .attributes(let id, _): id
        }
    }

    static func decode(_ payload: [UInt8]) throws -> SFTPResponse {
        var r = SFTPReader(payload)
        let type = try r.u8()
        if type == 2 {
            let version = try r.u32()
            var extensions: [String: String] = [:]
            while !r.isAtEnd { extensions[try r.string()] = try r.string() }
            return .version(version, extensions: extensions)
        }
        let id = try r.u32()
        switch type {
        case 101: return .status(id: id, code: try r.u32(), message: (try? r.string()) ?? "")
        case 102: return .handle(id: id, handle: try r.stringBytes())
        case 103: return .data(id: id, bytes: try r.stringBytes())
        case 104:
            let count = try r.u32()
            var entries: [SFTPNameEntry] = []
            for _ in 0..<count {
                entries.append(SFTPNameEntry(filename: try r.string(), longname: try r.string(), attributes: try r.attributes()))
            }
            return .name(id: id, entries: entries)
        case 105: return .attributes(id: id, try r.attributes())
        default: throw SFTPError.malformed("unknown packet type \(type)")
        }
    }
}

enum SFTPPacket {
    static let initType: UInt8 = 1

    /// A length-prefixed frame around `payload`.
    static func frame(_ payload: [UInt8]) -> [UInt8] {
        var w = SFTPWriter()
        w.u32(UInt32(payload.count))
        return w.bytes + payload
    }

    static func initPacket(version: UInt32 = 3) -> [UInt8] {
        var w = SFTPWriter()
        w.u8(initType); w.u32(version)
        return frame(w.bytes)
    }
}

/// Cuts a byte stream, which arrives in arbitrary pieces, into whole SFTP packets.
struct SFTPFramer {
    /// Larger than any real packet (servers cap near 256 KiB); a bigger length is a broken stream.
    static let maxPacket = 4 * 1024 * 1024

    private var pending: [UInt8] = []

    /// Adds bytes and returns every packet payload now complete.
    mutating func feed(_ bytes: [UInt8]) throws -> [[UInt8]] {
        pending += bytes
        var packets: [[UInt8]] = []
        var start = 0
        while pending.count - start >= 4 {
            let length = pending[start..<start + 4].reduce(0) { Int($0) << 8 | Int($1) }
            guard length >= 1, length <= Self.maxPacket else { throw SFTPError.malformed("packet length \(length)") }
            guard pending.count - start - 4 >= length else { break }
            packets.append(Array(pending[start + 4..<start + 4 + length]))
            start += 4 + length
        }
        if start > 0 { pending.removeFirst(start) }
        return packets
    }
}
