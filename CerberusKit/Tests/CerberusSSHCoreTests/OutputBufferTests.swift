import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("Terminal output buffer")
struct OutputBufferTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @Test("Bytes come out in order and none are lost across slices")
    func lossless() {
        let buffer = OutputBuffer(highWatermark: 1 << 20, lowWatermark: 1 << 10)
        var sent: [UInt8] = []
        for chunk in 0..<50 {
            let bytes = (0..<137).map { UInt8(truncatingIfNeeded: chunk &* 31 &+ $0) }
            sent += bytes
            buffer.append(bytes)
        }

        var received: [UInt8] = []
        while true {
            let slice = buffer.drain(limit: 100)
            if slice.isEmpty { break }
            #expect(slice.count <= 100)
            received += slice
        }
        #expect(received == sent)
        #expect(buffer.count == 0)
    }

    @Test("The consumer is woken only on the empty-to-non-empty edge")
    func wakesOnEdge() {
        let buffer = OutputBuffer()
        let wakes = Counter()
        buffer.connect(wake: { wakes.bump() }, resume: {})

        buffer.append([1])
        buffer.append([2])
        #expect(wakes.count == 1)

        _ = buffer.drain()
        buffer.append([3])
        #expect(wakes.count == 2)
    }

    @Test("The producer is told to stop at the high watermark and resumes below the low one")
    func backPressure() {
        let buffer = OutputBuffer(highWatermark: 100, lowWatermark: 20)
        let resumes = Counter()
        buffer.connect(wake: {}, resume: { resumes.bump() })

        #expect(buffer.append([UInt8](repeating: 0, count: 60)) == true)
        #expect(buffer.append([UInt8](repeating: 0, count: 60)) == false)   // 120 ≥ 100

        _ = buffer.drain(limit: 60)          // 60 left: still above the low mark
        #expect(resumes.count == 0)
        _ = buffer.drain(limit: 45)          // 15 left
        #expect(resumes.count == 1)

        _ = buffer.drain()
        #expect(resumes.count == 1)           // resumes once, not per drain
    }
}
