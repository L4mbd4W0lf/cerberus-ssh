import Foundation

/// A server's files through its shell, for a server that has no SFTP: `ls` to list, `cat` and `tail` to read and
/// write, `mkdir`, `mv`, `chmod` and the like for the rest. It runs a short command for each thing it is
/// asked, so it is much slower than SFTP, and it only works where the account has a shell (a server that allows
/// nothing but `scp` cannot be browsed this way at all).
///
/// Paths are always absolute, so no command needs `--`: it is not understood by every small `ls` and `rm`.
public struct ShellFileBackend: FileBackend {
    public let displayName: String
    private let executor: any RemoteExecuting

    public init(executor: any RemoteExecuting, displayName: String) {
        self.executor = executor
        self.displayName = displayName
    }

    public var isRemote: Bool { true }
    public var supportsParallelIO: Bool { false }

    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func q(_ text: String) -> String { Self.quote(text) }

    private func text(_ command: String, allowing: Set<Int> = [0]) async throws -> (String, Int) {
        let result = try await executor.run(command, allowing: allowing)
        return (String(decoding: result.output, as: UTF8.self), result.status)
    }

    public func home() async throws -> String {
        let (output, _) = try await text("printf %s \"$HOME\"")
        return output.isEmpty ? "/" : output
    }

    // MARK: Listing

    public func list(_ path: String) async throws -> [FileEntry] {
        let directory = path.hasSuffix("/") ? path : path + "/"
        let (output, _) = try await text("TZ=UTC LC_ALL=C ls -lAn \(q(directory))")
        var entries = output.split(separator: "\n").compactMap { Self.parse(String($0), in: path, now: Date()) }
        try await resolveLinks(&entries)
        return entries
    }

    public func stat(_ path: String) async throws -> FileEntry? {
        let command = "TZ=UTC LC_ALL=C ls -ldn \(q(path))"
        let result = try await executor.run(command, allowing: [0, 1, 2])
        if result.status != 0 { return nil }   // ls says the file is not there; an error would be a different status or text
        guard let line = String(decoding: result.output, as: UTF8.self).split(separator: "\n").first,
              var entry = Self.parse(String(line), in: POSIXPath.parent(path), now: Date(), fullPath: path) else { return nil }
        var one = [entry]
        try await resolveLinks(&one)
        entry = one[0]
        return entry
    }

    /// A link to a folder is shown as a folder: one command asks about all the links of a listing.
    private func resolveLinks(_ entries: inout [FileEntry]) async throws {
        let links = entries.indices.filter { entries[$0].isSymlink }
        guard !links.isEmpty else { return }
        let paths = links.map { q(entries[$0].path) }.joined(separator: " ")
        let (output, _) = try await text("for f in \(paths); do if [ -d \"$f\" ]; then echo d; else echo f; fi; done")
        let answers = output.split(separator: "\n")
        for (n, index) in links.enumerated() where n < answers.count && answers[n] == "d" { entries[index].isDirectory = true; entries[index].size = nil }
    }

    /// One line of `ls -ln`: mode, links, owner, group, size, month, day, time or year, then the name.
    static func parse(_ line: String, in directory: String, now: Date, fullPath: String? = nil) -> FileEntry? {
        var fields: [Substring] = []
        var rest = Substring(line)
        for _ in 0..<8 {
            rest = rest.drop { $0 == " " }
            guard let end = rest.firstIndex(of: " ") else { return nil }
            fields.append(rest[..<end])
            rest = rest[end...]
        }
        var name = String(rest.drop { $0 == " " })
        guard !name.isEmpty, let kind = fields[0].first, fields[0].count >= 10 else { return nil }
        if kind == "l", let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
        if fullPath != nil { name = POSIXPath.name(fullPath!) }
        guard let size = UInt64(fields[4]) else { return nil }   // a device node ("8, 0") is not a file to copy
        let isDirectory = kind == "d"
        return FileEntry(
            name: name, path: fullPath ?? POSIXPath.join(directory, name), isDirectory: isDirectory, isSymlink: kind == "l",
            size: isDirectory ? nil : size, modified: modified(month: fields[5], day: fields[6], timeOrYear: fields[7], now: now),
            mode: mode(of: Array(fields[0])), uid: UInt32(fields[2]), gid: UInt32(fields[3])
        )
    }

    private static func mode(of text: [Character]) -> UInt32 {
        var bits: UInt32 = 0
        func triple(_ start: Int, _ shift: UInt32, special: UInt32, setChars: (Character, Character)) {
            if text[start] == "r" { bits |= 0o4 << shift }
            if text[start + 1] == "w" { bits |= 0o2 << shift }
            switch text[start + 2] {
            case "x": bits |= 0o1 << shift
            case setChars.0: bits |= (0o1 << shift) | special
            case setChars.1: bits |= special
            default: break
            }
        }
        triple(1, 6, special: 0o4000, setChars: ("s", "S"))
        triple(4, 3, special: 0o2000, setChars: ("s", "S"))
        triple(7, 0, special: 0o1000, setChars: ("t", "T"))
        return bits
    }

    private static func modified(month: Substring, day: Substring, timeOrYear: Substring, now: Date) -> Date? {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard let m = months.firstIndex(of: String(month)), let d = Int(day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var parts = DateComponents(month: m + 1, day: d)
        if timeOrYear.contains(":") {
            let clock = timeOrYear.split(separator: ":").compactMap { Int($0) }
            guard clock.count == 2 else { return nil }
            parts.hour = clock[0]; parts.minute = clock[1]
            parts.year = calendar.component(.year, from: now)
            // A time with no year means the last six months: one that would be in the future is last year's.
            if let date = calendar.date(from: parts), date > now.addingTimeInterval(86_400) { parts.year = parts.year! - 1 }
        } else {
            parts.year = Int(timeOrYear)
        }
        return calendar.date(from: parts)
    }

    // MARK: Changing things

    public func makeDirectory(_ path: String) async throws { _ = try await text("mkdir \(q(path))") }

    public func remove(_ path: String, isDirectory: Bool) async throws {
        _ = try await text(isDirectory ? "rmdir \(q(path))" : "rm \(q(path))")
    }

    public func rename(_ from: String, to: String) async throws { _ = try await text("mv \(q(from)) \(q(to))") }

    public func setPermissions(_ path: String, _ mode: UInt32) async throws {
        _ = try await text("chmod \(String(mode & 0o7777, radix: 8)) \(q(path))")
    }

    public func setModified(_ path: String, _ date: Date) async throws {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMddHHmm.ss"
        _ = try await text("TZ=UTC touch -t \(format.string(from: date)) \(q(path))")
    }

    public func readLink(_ path: String) async throws -> String {
        let (output, _) = try await text("readlink \(q(path))")
        return output.hasSuffix("\n") ? String(output.dropLast()) : output
    }

    public func makeSymlink(at path: String, to target: String) async throws { _ = try await text("ln -s \(q(target)) \(q(path))") }

    public func setOwner(_ path: String, uid: UInt32, gid: UInt32) async throws { _ = try await text("chown \(uid):\(gid) \(q(path))") }

    // MARK: Content

    public func openRead(_ path: String) async throws -> any FileReading { ShellReader(executor: executor, path: path) }

    public func openWrite(_ path: String, keepingContent: Bool) async throws -> any FileWriting {
        var start: UInt64 = 0
        if keepingContent, let existing = try await stat(path) { start = existing.size ?? 0 }
        let process = try await executor.start((keepingContent ? "cat >> " : "cat > ") + q(path))
        return ShellWriter(process: process, nextOffset: start)
    }
}

/// Reads a file as the output of `cat` (or `tail` from an offset), which only goes forward: a read at another offset
/// starts the command again from there.
private actor ShellReader: FileReading {
    private let executor: any RemoteExecuting
    private let path: String
    private var process: (any RemoteProcess)?
    private var position: UInt64 = 0
    private var pending: [UInt8] = []
    private var ended = false

    init(executor: any RemoteExecuting, path: String) { self.executor = executor; self.path = path }

    func read(offset: UInt64, length: Int) async throws -> [UInt8] {
        if process == nil || offset != position { try await restart(at: offset) }
        while pending.count < length, !ended {
            if let chunk = try await process?.read() { pending += chunk } else { ended = true }
        }
        if pending.isEmpty, ended, let process {
            let status = await process.exitStatus() ?? 0
            if status != 0 {
                throw RemoteCommandFailed(command: "read", status: status, message: (await process.errorText()).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        let out = Array(pending.prefix(length))
        pending.removeFirst(out.count)
        position += UInt64(out.count)
        return out
    }

    private func restart(at offset: UInt64) async throws {
        await process?.close()
        pending = []
        ended = false
        position = offset
        let quoted = ShellFileBackend.quote(path)
        process = try await executor.start(offset == 0 ? "cat \(quoted)" : "tail -c +\(offset + 1) \(quoted)")
        await process?.closeInput()
    }

    func close() async { await process?.close(); process = nil }
}

/// Writes a file by feeding `cat > path`: in order, from where it begins (or, to carry on, from where it ends).
private actor ShellWriter: FileWriting {
    private let process: any RemoteProcess
    private var nextOffset: UInt64

    init(process: any RemoteProcess, nextOffset: UInt64) { self.process = process; self.nextOffset = nextOffset }

    func write(offset: UInt64, data: [UInt8]) async throws {
        guard offset == nextOffset else {
            throw RemoteCommandFailed(command: "write", status: nil, message: "The server's shell can only take a file in order.")
        }
        try await process.write(data)
        nextOffset += UInt64(data.count)
    }

    func finish() async throws {
        await process.closeInput()
        while try await process.read() != nil {}
        let status = await process.exitStatus() ?? 0
        let message = (await process.errorText()).trimmingCharacters(in: .whitespacesAndNewlines)
        await process.close()
        if status != 0 { throw RemoteCommandFailed(command: "write", status: status, message: message) }
    }

    func abandon() async { await process.close() }
}
