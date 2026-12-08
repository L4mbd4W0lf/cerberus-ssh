import Testing
import Foundation
@testable import CerberusSSHCore

/// A transport whose far end is a closure: the "server" is a test.
final class ScriptedTransport: SFTPTransport, @unchecked Sendable {
    let incoming: AsyncStream<[UInt8]>
    private let continuation: AsyncStream<[UInt8]>.Continuation
    private let lock = NSLock()
    private var framer = SFTPFramer()
    private var sent: [[UInt8]] = []
    private let onRequest: @Sendable (UInt8, UInt32, [UInt8], ScriptedTransport) -> Void

    private let answersInit: Bool

    init(answersInit: Bool = true, onRequest: @escaping @Sendable (UInt8, UInt32, [UInt8], ScriptedTransport) -> Void) {
        (incoming, continuation) = AsyncStream.makeStream()
        self.answersInit = answersInit
        self.onRequest = onRequest
    }

    func reply(_ payload: [UInt8]) { continuation.yield(SFTPPacket.frame(payload)) }
    func replyInPieces(_ payload: [UInt8]) {
        for byte in SFTPPacket.frame(payload) { continuation.yield([byte]) }
    }
    func drop() { continuation.finish() }

    func send(_ bytes: [UInt8]) async throws {
        let packets = try lock.withLock { try framer.feed(bytes) }
        for packet in packets {
            if packet[0] == 1 { if answersInit { reply([2, 0, 0, 0, 3]) }; continue }
            var r = SFTPReader(Array(packet.dropFirst()))
            let id = try r.u32()
            onRequest(packet[0], id, Array(packet.dropFirst(5)), self)
        }
    }
    func close() async { continuation.finish() }

    static func status(_ id: UInt32, _ code: UInt32, _ message: String = "") -> [UInt8] {
        var w = SFTPWriter(); w.u8(101); w.u32(id); w.u32(code); w.string(message); w.string("")
        return w.bytes
    }
    static func handle(_ id: UInt32, _ bytes: [UInt8]) -> [UInt8] {
        var w = SFTPWriter(); w.u8(102); w.u32(id); w.string(bytes); return w.bytes
    }
    static func data(_ id: UInt32, _ bytes: [UInt8]) -> [UInt8] {
        var w = SFTPWriter(); w.u8(103); w.u32(id); w.string(bytes); return w.bytes
    }
    static func names(_ id: UInt32, _ names: [String]) -> [UInt8] {
        var w = SFTPWriter(); w.u8(104); w.u32(id); w.u32(UInt32(names.count))
        for name in names { w.string(name); w.string(""); w.attributes(SFTPAttributes(permissions: 0o100644)) }
        return w.bytes
    }
}

@Suite("SFTP client")
struct SFTPClientTests {
    @Test("A server that speaks version 2 is refused")
    func oldVersion() async {
        let transport = ScriptedTransport { _, _, _, _ in }
        // Answer INIT with version 2 by hand.
        let old = OldServer()
        await #expect(throws: SFTPError.unsupportedVersion(2)) { _ = try await SFTPClient.start(over: old) }
        _ = transport
    }

    @Test("A server that never answers INIT is given up on")
    func silentServer() async {
        let silent = ScriptedTransport(answersInit: false) { _, _, _, _ in }
        await #expect(throws: SFTPError.noAnswer) { _ = try await SFTPClient.start(over: silent, timeout: .milliseconds(200)) }
    }

    @Test("A directory listing reads until end of file and drops . and ..")
    func listing() async throws {
        let transport = ScriptedTransport { type, id, _, t in
            switch type {
            case 11: t.reply(ScriptedTransport.handle(id, [9]))
            case 12:
                // First call gives names, second gives EOF.
                if Counter.shared.next() == 0 { t.reply(ScriptedTransport.names(id, [".", "..", "a", "b"])) }
                else { t.reply(ScriptedTransport.status(id, 1)) }
            case 4: t.reply(ScriptedTransport.status(id, 0))
            default: t.reply(ScriptedTransport.status(id, 8))
            }
        }
        Counter.shared.reset()
        let client = try await SFTPClient.start(over: transport)
        #expect(try await client.listDirectory("/x").map(\.filename) == ["a", "b"])
    }

    @Test("Several requests can be in flight and answers may come back in any order")
    func outOfOrder() async throws {
        let held = HeldRequests()
        let transport = ScriptedTransport { type, id, body, t in
            // Hold the first stat; answer both once the second has arrived, newest first.
            if held.add(id, t) { held.flushReversed() }
        }
        let client = try await SFTPClient.start(over: transport)
        let first = Task { await Result { try await client.stat("/a") } }
        // The second request is only sent once the first is in flight.
        try await Task.sleep(for: .milliseconds(50))
        let second = Task { await Result { try await client.stat("/b") } }
        let messages = [await first.value, await second.value].map { result -> String in
            if case .failure(let error as SFTPError) = result, case .status(_, let text) = error { return text }
            return "unexpected"
        }
        // Request ids are 1 and 2 in send order; each caller got the answer for its own id.
        #expect(messages == ["missing 1", "missing 2"])
    }

    @Test("A status other than OK becomes an error with the server's text")
    func statusError() async throws {
        let transport = ScriptedTransport { _, id, _, t in t.reply(ScriptedTransport.status(id, 3, "no way")) }
        let client = try await SFTPClient.start(over: transport)
        await #expect(throws: SFTPError.status(.permissionDenied, "no way")) { try await client.remove("/x") }
    }

    @Test("Reading at the end gives an empty result, not an error")
    func readEOF() async throws {
        let transport = ScriptedTransport { type, id, _, t in
            t.reply(type == 4 ? ScriptedTransport.status(id, 0) : type == 3 ? ScriptedTransport.handle(id, [1]) : ScriptedTransport.status(id, 1))
        }
        let client = try await SFTPClient.start(over: transport)
        let handle = try await client.open("/f", flags: .read)
        #expect(try await client.read(handle, offset: 10).isEmpty)
    }

    @Test("An answer that arrives a byte at a time is still understood")
    func trickle() async throws {
        let transport = ScriptedTransport { _, id, _, t in t.replyInPieces(ScriptedTransport.data(id, [1, 2, 3])) }
        let client = try await SFTPClient.start(over: transport)
        let handle = SFTPClient.Handle(bytes: [1])
        #expect(try await client.read(handle, offset: 0) == [1, 2, 3])
    }

    @Test("Requests still waiting when the channel drops fail with .closed")
    func dropped() async throws {
        let transport = ScriptedTransport { _, _, _, t in t.drop() }
        let client = try await SFTPClient.start(over: transport)
        await #expect(throws: SFTPError.closed) { _ = try await client.stat("/x") }
        await #expect(throws: SFTPError.closed) { _ = try await client.stat("/y") }
    }
}

private final class Counter: @unchecked Sendable {
    static let shared = Counter()
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
    func reset() { lock.withLock { value = 0 } }
}

private final class HeldRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [(UInt32, ScriptedTransport)] = []
    func add(_ id: UInt32, _ t: ScriptedTransport) -> Bool { lock.withLock { held.append((id, t)); return held.count == 2 } }
    func flushReversed() {
        let items = lock.withLock { held }
        for (id, t) in items.reversed() { t.reply(ScriptedTransport.status(id, 2, "missing \(id)")) }
    }
}

private struct OldServer: SFTPTransport {
    let incoming: AsyncStream<[UInt8]>
    private let continuation: AsyncStream<[UInt8]>.Continuation
    init() { (incoming, continuation) = AsyncStream.makeStream() }
    func send(_ bytes: [UInt8]) async throws { continuation.yield(SFTPPacket.frame([2, 0, 0, 0, 2])) }
    func close() async { continuation.finish() }
}

private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async { do { self = .success(try await body()) } catch { self = .failure(error) } }
}
