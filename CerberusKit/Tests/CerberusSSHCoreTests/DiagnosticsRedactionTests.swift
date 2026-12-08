import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("Diagnostics are redacted")
struct DiagnosticsRedactionTests {
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    @Test("A line that carries a secret is written without it")
    func lineIsRedacted() {
        let collected = Collected()
        let sink = DiagnosticSink(verbosity: 3, label: "test") { collected.add($0.message) }
        sink.log(1, "auth failed with password=hunter2 for deploy")
        sink.log(1, "key -----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----")
        sink.log(2, "an ordinary line about aes256-ctr")
        #expect(collected.all.count == 3)
        #expect(!collected.all.joined().contains("hunter2") && !collected.all.joined().contains("AAAA"))
        #expect(collected.all[0] == "auth failed with password=[removed] for deploy")
        #expect(collected.all[2] == "an ordinary line about aes256-ctr")
    }
}
