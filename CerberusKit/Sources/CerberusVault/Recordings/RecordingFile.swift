import Foundation
import CryptoKit
import CerberusModels

/// Why a session recording could not be read.
public enum RecordingError: Error, Equatable, CustomStringConvertible {
    case notARecording
    case unsupportedVersion(UInt8)
    /// The first frame would not decrypt, so this is a different key (or another Mac's recording).
    case wrongKey
    /// A frame in the middle of the file failed authentication: it was altered or reordered.
    case corrupt(String)

    public var description: String {
        switch self {
        case .notARecording: "This is not a CerberusSSH session recording."
        case .unsupportedVersion(let version): "This recording uses format version \(version), which this version can't read."
        case .wrongKey: "This recording was written with a different vault key, so it can't be decrypted on this Mac."
        case .corrupt(let detail): "The recording is damaged or has been altered (\(detail))."
        }
    }
}

/// The on-disk `.clog` format: a plain header, then independently sealed frames, so a
/// recording is readable up to the point a crash cut it off.
///
/// ```
/// header: "CLOG" | version u8 | recordingID[16]
/// frame:  length u32be | nonce[12] | ciphertext | tag[16]       (length covers all three)
/// frame plaintext: records, each  kind u8 | offsetMS u32be | length u32be | payload
/// AAD for frame n: header ‖ n as u64be
/// ```
///
/// Binding the frame number into the authenticated data means frames cannot be dropped from the
/// middle, duplicated or reordered without detection. The key is a subkey of the vault data key
/// (see `Vault.sessionRecordingKey()`), so recordings never leave the Mac in a form that can be read.
public enum RecordingFile {
    static let magic = Array("CLOG".utf8)
    static let version: UInt8 = 1
    static let headerLength = 4 + 1 + 16
    static let nonceLength = 12
    static let tagLength = 16

    enum Kind: UInt8 {
        case output = 1, input = 2, meta = 3, resize = 4, end = 5, redacted = 6
    }

    static func additionalData(header: Data, frame: UInt64) -> Data {
        var data = header
        var index = frame.bigEndian
        withUnsafeBytes(of: &index) { data.append(contentsOf: $0) }
        return data
    }

    static func encode(kind: Kind, offsetMS: UInt32, payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [kind.rawValue]
        out += offsetMS.bytesBE
        out += UInt32(payload.count).bytesBE
        out += payload
        return out
    }
}

extension UInt32 {
    /// Four bytes, most significant first.
    var bytesBE: [UInt8] {
        [UInt8(truncatingIfNeeded: self >> 24), UInt8(truncatingIfNeeded: self >> 16),
         UInt8(truncatingIfNeeded: self >> 8), UInt8(truncatingIfNeeded: self)]
    }
}

// MARK: - Writer

/// Appends a session to an encrypted recording. Safe to call from any thread; frames are sealed and
/// written on a private queue, at least once a second, so a crash loses at most that much.
public final class RecordingWriter: @unchecked Sendable {
    public let url: URL

    private let key: SymmetricKey
    private let header: Data
    private let handle: FileHandle
    private let start = ContinuousClock.now
    private let queue = DispatchQueue(label: "cerberusssh.session-recording")

    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var frameIndex: UInt64 = 0
    private var flushScheduled = false
    private var isClosed = false
    private var failure: (any Error)?

    private static let frameThreshold = 64 * 1024

    /// Creates the file (mode 0600, in a 0700 directory) and writes the header and metadata.
    public init(url: URL, key: SymmetricKey, meta: RecordingMeta) throws {
        self.url = url
        self.key = key

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)

        var header = Data(RecordingFile.magic)
        header.append(RecordingFile.version)
        header.append(contentsOf: withUnsafeBytes(of: UUID().uuid) { Array($0) })
        self.header = header
        try handle.write(contentsOf: header)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        buffer += RecordingFile.encode(kind: .meta, offsetMS: 0, payload: Array(try encoder.encode(meta)))
        try flushLocked()
    }

    /// `nil` while healthy; the first error once a write has failed (the recording stops there).
    public var error: (any Error)? { lock.withLock { failure } }

    private var offsetMS: UInt32 {
        let parts = (ContinuousClock.now - start).components
        return UInt32(clamping: parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    public func output(_ bytes: [UInt8]) { append(.output, bytes) }
    public func input(_ bytes: [UInt8]) { append(.input, bytes) }

    public func redacted(byteCount: Int) {
        append(.redacted, UInt32(clamping: byteCount).bytesBE)
    }

    public func resize(columns: Int, rows: Int) {
        append(.resize, UInt32(clamping: columns).bytesBE + UInt32(clamping: rows).bytesBE)
    }

    private func append(_ kind: RecordingFile.Kind, _ payload: [UInt8]) {
        guard !payload.isEmpty else { return }
        let time = offsetMS
        let shouldFlushNow: Bool = lock.withLock {
            guard !isClosed, failure == nil else { return false }
            buffer += RecordingFile.encode(kind: kind, offsetMS: time, payload: payload)
            if buffer.count >= Self.frameThreshold { return true }
            if !flushScheduled {
                flushScheduled = true
                queue.asyncAfter(deadline: .now() + 1) { [self] in
                    lock.withLock { flushScheduled = false }
                    flush()
                }
            }
            return false
        }
        if shouldFlushNow { queue.async { [self] in flush() } }
    }

    /// Writes what is buffered as one frame.
    public func flush() {
        lock.withLock {
            guard failure == nil else { return }
            do { try flushLocked() } catch { failure = error }
        }
    }

    /// Writes the closing marker and everything still buffered. Idempotent.
    public func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            if failure == nil {
                buffer += RecordingFile.encode(kind: .end, offsetMS: offsetMS, payload: [0])
                do { try flushLocked() } catch { failure = error }
            }
            try? handle.close()
        }
    }

    /// Seals and writes the buffer. The caller holds `lock`.
    private func flushLocked() throws {
        guard !buffer.isEmpty else { return }
        let plaintext = Data(buffer)
        buffer = []

        let nonce = AES.GCM.Nonce()
        let box = try AES.GCM.seal(
            plaintext, using: key, nonce: nonce,
            authenticating: RecordingFile.additionalData(header: header, frame: frameIndex)
        )
        frameIndex += 1

        let sealedLength = RecordingFile.nonceLength + box.ciphertext.count + RecordingFile.tagLength
        var frame = Data(UInt32(sealedLength).bytesBE)
        frame.append(contentsOf: Data(nonce))
        frame.append(box.ciphertext)
        frame.append(box.tag)
        try handle.write(contentsOf: frame)
    }

    deinit { close() }
}

// MARK: - Reader

public enum RecordingReader {
    public static func read(url: URL, key: SymmetricKey) throws -> RecordingContents {
        try read(data: Data(contentsOf: url), key: key)
    }

    public static func read(data: Data, key: SymmetricKey) throws -> RecordingContents {
        let bytes = [UInt8](data)
        guard bytes.count >= RecordingFile.headerLength, Array(bytes[0..<4]) == RecordingFile.magic else {
            throw RecordingError.notARecording
        }
        guard bytes[4] == RecordingFile.version else { throw RecordingError.unsupportedVersion(bytes[4]) }
        let header = Data(bytes[0..<RecordingFile.headerLength])

        var meta: RecordingMeta?
        var events: [RecordingEvent] = []
        var sawEnd = false
        var offset = RecordingFile.headerLength
        var frame: UInt64 = 0

        while offset + 4 <= bytes.count {
            let length = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            let minimum = RecordingFile.nonceLength + RecordingFile.tagLength
            guard length >= minimum else { throw RecordingError.corrupt("frame \(frame) has an impossible length") }
            // A frame that runs past the end of the file is a crash mid-write: keep what we have.
            guard offset + 4 + length <= bytes.count else { break }

            let sealed = Array(bytes[(offset + 4)..<(offset + 4 + length)])
            let plaintext: Data
            do {
                let box = try AES.GCM.SealedBox(
                    nonce: AES.GCM.Nonce(data: sealed[0..<RecordingFile.nonceLength]),
                    ciphertext: sealed[RecordingFile.nonceLength..<(sealed.count - RecordingFile.tagLength)],
                    tag: sealed[(sealed.count - RecordingFile.tagLength)...]
                )
                plaintext = try AES.GCM.open(box, using: key, authenticating: RecordingFile.additionalData(header: header, frame: frame))
            } catch {
                throw frame == 0 ? RecordingError.wrongKey : RecordingError.corrupt("frame \(frame) failed authentication")
            }

            try parse(Array(plaintext), meta: &meta, events: &events, sawEnd: &sawEnd)
            offset += 4 + length
            frame += 1
        }

        guard let meta else { throw RecordingError.corrupt("no metadata") }
        return RecordingContents(meta: meta, events: events, isComplete: sawEnd)
    }

    private static func parse(
        _ bytes: [UInt8], meta: inout RecordingMeta?, events: inout [RecordingEvent], sawEnd: inout Bool
    ) throws {
        var index = 0
        func u32(_ at: Int) -> UInt32 { bytes[at..<(at + 4)].reduce(0) { ($0 << 8) | UInt32($1) } }

        while index < bytes.count {
            guard index + 9 <= bytes.count, let kind = RecordingFile.Kind(rawValue: bytes[index]) else {
                throw RecordingError.corrupt("bad record")
            }
            let time = u32(index + 1)
            let length = Int(u32(index + 5))
            guard index + 9 + length <= bytes.count else { throw RecordingError.corrupt("record overruns its frame") }
            let payload = Array(bytes[(index + 9)..<(index + 9 + length)])
            index += 9 + length

            switch kind {
            case .meta:
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                meta = try? decoder.decode(RecordingMeta.self, from: Data(payload))
            case .output: events.append(.output(offsetMS: time, bytes: payload))
            case .input: events.append(.input(offsetMS: time, bytes: payload))
            case .redacted where payload.count == 4:
                events.append(.inputRedacted(offsetMS: time, byteCount: Int(u32Value(payload))))
            case .resize where payload.count == 8:
                events.append(.resize(offsetMS: time, columns: Int(u32Value(Array(payload[0..<4]))), rows: Int(u32Value(Array(payload[4..<8])))))
            case .end: sawEnd = true
            default: break
            }
        }
    }

    private static func u32Value(_ bytes: [UInt8]) -> UInt32 { bytes.reduce(0) { ($0 << 8) | UInt32($1) } }
}

// MARK: - Changing a recording's key

/// Seals an existing recording under another key, frame by frame, for when the vault key it was written with is
/// going away (see ``VaultKeyMerge``).
public enum RecordingRekey {
    public enum Outcome: Equatable, Sendable {
        /// Now sealed under the new key.
        case rekeyed
        /// Already sealed under the new key (or holds no frames), so left alone.
        case alreadyCurrent
        /// Opens under none of the keys given, or is damaged, so left as it was.
        case unreadable
    }

    /// Rewrites the recording at `url` under `new`, if it opens under one of `old`. The file is replaced only once
    /// the whole new copy is written; until then, and if anything fails, the original is untouched. A frame cut off
    /// at the end by a crash is dropped, as the reader would ignore it anyway.
    public static func rekey(url: URL, from old: [SymmetricKey], to new: SymmetricKey) throws -> Outcome {
        let bytes = [UInt8](try Data(contentsOf: url))
        guard bytes.count >= RecordingFile.headerLength, Array(bytes[0..<4]) == RecordingFile.magic,
              bytes[4] == RecordingFile.version else { return .unreadable }
        let header = Data(bytes[0..<RecordingFile.headerLength])
        let minimum = RecordingFile.nonceLength + RecordingFile.tagLength

        // The frames, as they lie in the file.
        var frames: [[UInt8]] = []
        var offset = RecordingFile.headerLength
        while offset + 4 <= bytes.count {
            let length = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard length >= minimum else { return .unreadable }
            guard offset + 4 + length <= bytes.count else { break }
            frames.append(Array(bytes[(offset + 4)..<(offset + 4 + length)]))
            offset += 4 + length
        }
        guard !frames.isEmpty else { return .alreadyCurrent }

        func open(_ sealed: [UInt8], frame: UInt64, with key: SymmetricKey) -> Data? {
            guard let box = try? AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: sealed[0..<RecordingFile.nonceLength]),
                ciphertext: sealed[RecordingFile.nonceLength..<(sealed.count - RecordingFile.tagLength)],
                tag: sealed[(sealed.count - RecordingFile.tagLength)...]
            ) else { return nil }
            return try? AES.GCM.open(box, using: key, authenticating: RecordingFile.additionalData(header: header, frame: frame))
        }

        if open(frames[0], frame: 0, with: new) != nil { return .alreadyCurrent }
        guard let oldKey = old.first(where: { open(frames[0], frame: 0, with: $0) != nil }) else { return .unreadable }

        var rewritten = header
        for (index, sealed) in frames.enumerated() {
            guard let plaintext = open(sealed, frame: UInt64(index), with: oldKey) else { return .unreadable }
            let box = try AES.GCM.seal(
                plaintext, using: new, nonce: AES.GCM.Nonce(),
                authenticating: RecordingFile.additionalData(header: header, frame: UInt64(index))
            )
            rewritten.append(contentsOf: UInt32(RecordingFile.nonceLength + box.ciphertext.count + RecordingFile.tagLength).bytesBE)
            rewritten.append(contentsOf: Data(box.nonce))
            rewritten.append(box.ciphertext)
            rewritten.append(box.tag)
        }

        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).rekey")
        guard FileManager.default.createFile(atPath: temporary.path, contents: rewritten, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return .rekeyed
    }
}
