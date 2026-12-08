import Testing
import Foundation
@testable import CerberusModels

@MainActor
@Suite("Jump chain resolution")
struct JumpChainResolverTests {
    private func makeHost(_ name: String, jumps: [UUID] = []) -> SSHHost {
        SSHHost(name: name, hostname: "\(name).example.com", jumpHostIDs: jumps)
    }

    private func lookup(_ hosts: [SSHHost]) -> (UUID) -> SSHHost? {
        let index = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        return { index[$0] }
    }

    @Test("A host with no jump hosts resolves to an empty chain")
    func noJumps() throws {
        let host = makeHost("direct")
        #expect(try JumpChainResolver.resolve(for: host, lookup: lookup([host])).isEmpty)
    }

    @Test("Hops are returned in dial order")
    func preservesOrder() throws {
        let first = makeHost("edge")
        let second = makeHost("core")
        let target = makeHost("db", jumps: [first.id, second.id])

        let chain = try JumpChainResolver.resolve(
            for: target,
            lookup: lookup([first, second, target])
        )

        #expect(chain.map(\.name) == ["edge", "core"])
    }

    @Test("Nested chains are flattened outermost-first")
    func flattensNestedChains() throws {
        let bastion = makeHost("bastion")
        let middle = makeHost("middle", jumps: [bastion.id])
        let target = makeHost("target", jumps: [middle.id])

        let chain = try JumpChainResolver.resolve(
            for: target,
            lookup: lookup([bastion, middle, target])
        )

        // bastion must be dialled before middle, which is dialled before target.
        #expect(chain.map(\.name) == ["bastion", "middle"])
    }

    @Test("A host that jumps through itself is rejected")
    func selfReference() {
        let host = makeHost("loop")
        host.jumpHostIDs = [host.id]

        #expect(throws: JumpChainResolver.ChainError.cycleDetected(at: host.id)) {
            _ = try JumpChainResolver.resolve(for: host, lookup: lookup([host]))
        }
    }

    @Test("A cycle between two hosts is rejected rather than looping forever")
    func mutualCycle() {
        let a = makeHost("a")
        let b = makeHost("b", jumps: [a.id])
        a.jumpHostIDs = [b.id]

        #expect(throws: JumpChainResolver.ChainError.self) {
            _ = try JumpChainResolver.resolve(for: a, lookup: lookup([a, b]))
        }
    }

    @Test("Chains deeper than the limit are rejected")
    func depthLimit() {
        var hosts: [SSHHost] = []
        var previous: SSHHost?
        for index in 0...(JumpChainResolver.maximumDepth + 1) {
            let host = makeHost("hop\(index)", jumps: previous.map { [$0.id] } ?? [])
            hosts.append(host)
            previous = host
        }
        let target = makeHost("target", jumps: [previous!.id])
        hosts.append(target)

        #expect(throws: JumpChainResolver.ChainError.self) {
            _ = try JumpChainResolver.resolve(for: target, lookup: lookup(hosts))
        }
    }

    @Test("A chain referencing a deleted host reports which one is missing")
    func unknownHost() {
        let missing = UUID()
        let host = makeHost("target", jumps: [missing])

        #expect(throws: JumpChainResolver.ChainError.unknownHost(missing)) {
            _ = try JumpChainResolver.resolve(for: host, lookup: lookup([host]))
        }
    }

    @Test("Validation catches a cycle before it is saved")
    func validateRejectsCycle() {
        let a = makeHost("a")
        let b = makeHost("b", jumps: [a.id])

        #expect(JumpChainResolver.validate(proposedChain: [b.id], for: a, lookup: lookup([a, b])) != nil)
        #expect(JumpChainResolver.validate(proposedChain: [], for: a, lookup: lookup([a, b])) == nil)
    }
}

@Suite("Connection lifecycle")
struct ConnectionStateTests {
    @Test("Only an active channel accepts terminal input")
    func liveStates() {
        #expect(ConnectionState.active.isLive)
        #expect(ConnectionState.channelOpen.isLive)
        #expect(!ConnectionState.authenticating.isLive)
        #expect(!ConnectionState.idle.isLive)
        #expect(!ConnectionState.disconnected(reason: .remoteClosed).isLive)
    }

    @Test(
        "Transient failures may auto-reconnect",
        arguments: [
            DisconnectReason.remoteClosed,
            .timedOut,
            .keepAliveFailed,
            .transportError("broken pipe"),
        ]
    )
    func recoverableReasons(reason: DisconnectReason) {
        #expect(reason.isRecoverable)
        #expect(ConnectionState.disconnected(reason: reason).permitsAutoReconnect)
    }

    @Test(
        "Credential and host-key failures never auto-reconnect",
        arguments: [
            DisconnectReason.userInitiated,
            .authenticationFailed("bad password"),
            .hostKeyMismatch(pattern: "h:22", expected: "SHA256:a", actual: "SHA256:b"),
            .hostKeyRejected,
        ]
    )
    func nonRecoverableReasons(reason: DisconnectReason) {
        #expect(!reason.isRecoverable)
        #expect(!ConnectionState.disconnected(reason: reason).permitsAutoReconnect)
    }

    @Test("A user-requested disconnect is not an error")
    func userDisconnectIsNotFatal() {
        #expect(!DisconnectReason.userInitiated.isFatal)
        #expect(DisconnectReason.hostKeyRejected.isFatal)
    }
}
