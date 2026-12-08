import Testing
import Foundation
import CryptoKit
import CerberusModels
@testable import CerberusVault

@Suite("Encrypted session recordings", .serialized)
struct RecordingFileTests {
    private let key = SymmetricKey(size: .bits256)
    private let meta = RecordingMeta(
        hostName: "prod-web", hostname: "web.example.com", username: "deploy",
        startedAt: Date(timeIntervalSince1970: 1_700_000_000), columns: 120, rows: 40, recordsInput: true
    )

    private func tempURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cerberus-log-\(UUID().uuidString)")
            .appendingPathComponent("session.clog")
    }

    private func write(_ build: (RecordingWriter) -> Void, to url: URL? = nil) throws -> URL {
        let url = url ?? tempURL()
        let writer = try RecordingWriter(url: url, key: key, meta: meta)
        build(writer)
        writer.close()
        return url
    }

    @Test("Everything written reads back, in order")
    func roundTrip() throws {
        let url = try write { log in
            log.output(Array("\u{1B}[32mhello\u{1B}[0m\r\n".utf8))
            log.input(Array("ls\r".utf8))
            log.resize(columns: 100, rows: 30)
            log.redacted(byteCount: 9)
            log.output(Array("done".utf8))
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let contents = try RecordingReader.read(url: url, key: key)
        #expect(contents.meta == meta)
        #expect(contents.isComplete)
        #expect(contents.events.count == 5)
        #expect(contents.events[0] == .output(offsetMS: contents.events[0].offsetMS, bytes: Array("\u{1B}[32mhello\u{1B}[0m\r\n".utf8)))
        if case .resize(_, let columns, let rows) = contents.events[2] { #expect(columns == 100 && rows == 30) } else { Issue.record("resize") }
        if case .inputRedacted(_, let count) = contents.events[3] { #expect(count == 9) } else { Issue.record("redacted") }
        #expect(contents.events.map(\.offsetMS) == contents.events.map(\.offsetMS).sorted(), "offsets never go backwards")
    }

    @Test("The file contains no readable text")
    func encrypted() throws {
        let url = try write { log in
            log.output(Array("SECRET-OUTPUT-MARKER".utf8))
            log.input(Array("SECRET-INPUT-MARKER".utf8))
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let raw = try Data(contentsOf: url)
        #expect(raw.range(of: Data("SECRET-OUTPUT-MARKER".utf8)) == nil)
        #expect(raw.range(of: Data("SECRET-INPUT-MARKER".utf8)) == nil)
        #expect(raw.range(of: Data("web.example.com".utf8)) == nil, "metadata is sealed too")
        #expect(raw.prefix(4) == Data("CLOG".utf8))
    }

    @Test("The file and its directory are private to the user")
    func permissions() throws {
        let url = try write { $0.output([1]) }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let file = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        let directory = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)[.posixPermissions] as? Int
        #expect(file == 0o600)
        #expect(directory == 0o700)
    }

    @Test("A different key cannot read it")
    func wrongKey() throws {
        let url = try write { $0.output([1, 2, 3]) }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(throws: RecordingError.wrongKey) {
            _ = try RecordingReader.read(url: url, key: SymmetricKey(size: .bits256))
        }
    }

    @Test("Altering any byte is detected")
    func tampering() throws {
        let url = try write { log in
            log.output(Array(repeating: 0x41, count: 200))
            log.flush()
            log.output(Array(repeating: 0x42, count: 200))
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)

        // Past the header, flipping a byte in a frame must fail authentication.
        for index in stride(from: RecordingFile.headerLength + 8, to: original.count, by: 23) {
            var changed = original
            changed[index] ^= 0x01
            #expect(throws: RecordingError.self, "byte \(index)") { _ = try RecordingReader.read(data: changed, key: key) }
        }
    }

    @Test("Frames cannot be swapped or dropped from the middle")
    func reordering() throws {
        let url = try write { log in
            for index in 0..<3 {
                log.output(Array("frame-\(index)".utf8))
                log.flush()
            }
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let data = [UInt8](try Data(contentsOf: url))

        // Split into frames, then swap the second and third.
        var frames: [[UInt8]] = []
        var offset = RecordingFile.headerLength
        while offset + 4 <= data.count {
            let length = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            frames.append(Array(data[offset..<(offset + 4 + length)]))
            offset += 4 + length
        }
        #expect(frames.count >= 4)
        var swapped = Array(data[0..<RecordingFile.headerLength])
        swapped += frames[0] + frames[2] + frames[1] + Array(frames.dropFirst(3).joined())
        #expect(throws: RecordingError.self) { _ = try RecordingReader.read(data: Data(swapped), key: key) }

        var dropped = Array(data[0..<RecordingFile.headerLength])
        dropped += frames[0] + frames[2] + Array(frames.dropFirst(3).joined())
        #expect(throws: RecordingError.self) { _ = try RecordingReader.read(data: Data(dropped), key: key) }
    }

    @Test("A log cut off mid-write still yields what came before, marked incomplete")
    func truncated() throws {
        let url = try write { log in
            log.output(Array("first".utf8)); log.flush()
            log.output(Array("second".utf8)); log.flush()
            log.output(Array("third".utf8))
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let full = try Data(contentsOf: url)

        // Cut into the last frame, as a crash would.
        let cut = full.prefix(full.count - 20)
        let contents = try RecordingReader.read(data: Data(cut), key: key)
        #expect(!contents.isComplete)
        let text = contents.events.compactMap { event -> String? in
            if case .output(_, let bytes) = event { String(decoding: bytes, as: UTF8.self) } else { nil }
        }
        #expect(text.prefix(2) == ["first", "second"])
    }

    @Test("A log that was never closed is incomplete; a closed one is complete")
    func completeness() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = try RecordingWriter(url: url, key: key, meta: meta)
        writer.output(Array("x".utf8))
        writer.flush()
        #expect(try RecordingReader.read(url: url, key: key).isComplete == false)
        writer.close()
        #expect(try RecordingReader.read(url: url, key: key).isComplete)
    }

    @Test("A large session spans many frames and reads back intact")
    func manyFrames() throws {
        var expected: [UInt8] = []
        let url = try write { log in
            for chunk in 0..<40 {
                let bytes = (0..<8_000).map { UInt8(truncatingIfNeeded: chunk &* 7 &+ $0) }
                expected += bytes
                log.output(bytes)
            }
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let contents = try RecordingReader.read(url: url, key: key)
        var joined: [UInt8] = []
        for case .output(_, let bytes) in contents.events { joined += bytes }
        #expect(joined == expected)
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        #expect(size > expected.count, "sealing adds framing overhead")
    }

    @Test("Other files are recognised as not logs")
    func notARecording() {
        #expect(throws: RecordingError.notARecording) { _ = try RecordingReader.read(data: Data("hello there, I am text".utf8), key: key) }
        var future = Data("CLOG".utf8)
        future.append(99)
        future.append(Data(repeating: 0, count: 40))
        #expect(throws: RecordingError.unsupportedVersion(99)) { _ = try RecordingReader.read(data: future, key: key) }
    }

    @Test("Writing after close is ignored and does not crash")
    func writeAfterClose() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = try RecordingWriter(url: url, key: key, meta: meta)
        writer.output(Array("a".utf8))
        writer.close()
        writer.output(Array("late".utf8))
        writer.close()
        let contents = try RecordingReader.read(url: url, key: key)
        #expect(contents.events.count == 1)
    }

    @Test("Output buffered but not yet flushed reaches the file within a couple of seconds")
    func timedFlush() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = try RecordingWriter(url: url, key: key, meta: meta)
        writer.output(Array("buffered".utf8))
        try await Task.sleep(for: .seconds(2))
        let contents = try RecordingReader.read(url: url, key: key)
        #expect(contents.events.count == 1, "a crash now would lose nothing")
        writer.close()
    }

    @Test("The log key is derived from the vault key and differs from it")
    func derivedKey() async throws {
        let store = InMemoryDataKeyStore()
        let vault = Vault(keyStore: store)
        try await vault.prepare()
        let recordingKey = try await vault.sessionRecordingKey()
        let again = try await vault.sessionRecordingKey()
        let dataKey = try #require(try store.loadKey())

        #expect(recordingKey.withUnsafeBytes { Data($0) } == again.withUnsafeBytes { Data($0) }, "stable")
        #expect(recordingKey.withUnsafeBytes { Data($0) } != dataKey.withUnsafeBytes { Data($0) }, "never the data key itself")
    }
}
