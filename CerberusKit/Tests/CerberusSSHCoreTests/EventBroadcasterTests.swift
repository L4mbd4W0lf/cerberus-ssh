import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("Event fan-out")
struct EventBroadcasterTests {

    /// `AsyncStream` is not a `Sequence`, so drain it explicitly.
    private func collect(_ stream: AsyncStream<TerminalEvent>) async -> [TerminalEvent] {
        var events: [TerminalEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    /// A distinguishable replayable event carrying `bytes`.
    private func tick(_ bytes: [UInt8]) -> TerminalEvent {
        .banner(bytes.map(String.init).joined(separator: ","))
    }

    private func outputBytes(_ events: [TerminalEvent]) -> [[UInt8]] {
        events.compactMap {
            guard case .banner(let text) = $0 else { return nil }
            let bytes = text.split(separator: ",").compactMap { UInt8($0) }
            return bytes.isEmpty ? nil : bytes
        }
    }

    @Test("Output wake-ups are not replayed to late subscribers")
    func wakeUpsAreTransient() async throws {
        let broadcaster = EventBroadcaster()
        broadcaster.yield(.outputAvailable)
        broadcaster.yield(.stateChanged(.active))
        let late = broadcaster.subscribe()
        broadcaster.finish()

        let received = await collect(late)
        #expect(received.count == 1)
        if case .stateChanged(.active) = received.first {} else { Issue.record("expected the state event") }
    }

    @Test("Every subscriber receives every event")
    func fansOutToAllSubscribers() async throws {
        let broadcaster = EventBroadcaster()
        let first = broadcaster.subscribe()
        let second = broadcaster.subscribe()

        broadcaster.yield(tick([1]))
        broadcaster.yield(tick([2]))
        broadcaster.finish()

        async let a = collect(first)
        async let b = collect(second)
        let (left, right) = await (a, b)

        #expect(outputBytes(left) == [[1], [2]])
        #expect(outputBytes(right) == [[1], [2]])
    }

    @Test("A late subscriber is primed with the backlog")
    func replaysBacklog() async throws {
        let broadcaster = EventBroadcaster()
        broadcaster.yield(.banner("motd"))
        broadcaster.yield(tick([7]))

        let late = broadcaster.subscribe()
        broadcaster.yield(tick([8]))
        broadcaster.finish()

        let received = await collect(late)
        #expect(outputBytes(received) == [[7], [8]])
        #expect(received.count == 3)
    }

    @Test("The replay buffer is bounded")
    func boundsReplayBuffer() async throws {
        let broadcaster = EventBroadcaster(replayLimit: 4)
        for index in 0..<10 {
            broadcaster.yield(tick([UInt8(index)]))
        }

        let late = broadcaster.subscribe()
        broadcaster.finish()

        #expect(outputBytes(await collect(late)) == [[6], [7], [8], [9]])
    }

    @Test("Subscribing after finish yields an empty, terminated stream")
    func subscribingAfterFinish() async throws {
        let broadcaster = EventBroadcaster()
        broadcaster.yield(tick([1]))
        broadcaster.finish()

        let received = await collect(broadcaster.subscribe())
        #expect(received.isEmpty)
    }

    @Test("finish is idempotent and stops further delivery")
    func finishIsIdempotent() async throws {
        let broadcaster = EventBroadcaster()
        let stream = broadcaster.subscribe()

        broadcaster.yield(tick([1]))
        broadcaster.finish()
        broadcaster.finish()
        broadcaster.yield(tick([2]))

        #expect(outputBytes(await collect(stream)) == [[1]])
    }

    @Test("Concurrent producers deliver every event to every subscriber")
    func concurrentProducers() async throws {
        let broadcaster = EventBroadcaster(replayLimit: 8192)
        let first = broadcaster.subscribe()
        let second = broadcaster.subscribe()

        await withTaskGroup(of: Void.self) { group in
            for producer in 0..<4 {
                group.addTask {
                    for index in 0..<100 {
                        broadcaster.yield(tick([UInt8(producer), UInt8(index)]))
                    }
                }
            }
        }
        broadcaster.finish()

        async let a = collect(first)
        async let b = collect(second)
        let (left, right) = await (a, b)

        #expect(left.count == 400)
        #expect(right.count == 400)
        // Per-producer ordering must survive the fan-out.
        for producer in 0..<4 {
            let indices = outputBytes(left).filter { $0[0] == UInt8(producer) }.map(\.[1])
            #expect(indices == (0..<100).map { UInt8($0) })
        }
    }
}
