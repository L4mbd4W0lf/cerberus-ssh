import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import CerberusModels
import CerberusVault

/// Process-wide event loop group. One group is shared by every session.
public enum SSHEventLoopGroupProvider {
    public static let shared: MultiThreadedEventLoopGroup = {
        MultiThreadedEventLoopGroup(numberOfThreads: max(2, System.coreCount / 2))
    }()
}

/// One SSH session and the single shell channel bound to it.
///
/// A connection is **single-use**: it dials once, and after it ends it cannot be
/// reconnected. Reconnecting means creating a new ``SSHConnection``, which keeps
/// every attempt's lifecycle and event stream self-contained.
///
/// The actor owns the NIO channels; nothing outside it touches them. The terminal
/// view observes ``events``, drains ``output`` and calls ``send(_:)``/``resize(to:)``.
///
/// There is intentionally no API to run anything locally: the only way to obtain a
/// live ``TerminalTransport`` is to complete an SSH handshake.
public actor SSHConnection: TerminalTransport {
    public let target: ConnectionTarget

    private let credentials: SSHCredentials
    private let jumpHops: [JumpHop]
    private let hostKeyStore: any HostKeyStore
    private let hostKeyApprover: HostKeyApprover?
    private let keyboardInteractive: KeyboardInteractiveResponder?
    private var recorder: (any TerminalRecorder)?
    private let group: EventLoopGroup

    /// The chain of transports, outermost (first jump host) to innermost (the target).
    private var transportChannels: [Channel] = []
    private var sessionChannel: Channel?
    /// The target's SSH handler. Touched only on its channel's event loop.
    private var targetHandler: NIOLoopBound<NIOSSHHandler>?
    private var keepAliveTask: Task<Void, Never>?
    private var forwards: [UUID: ForwardListener] = [:]
    private var remoteForwards: [UUID: RemoteForward] = [:]
    private nonisolated let remoteTable = RemoteForwardTable()
    /// The size the view last reported.
    private var currentSize: TerminalSize = .default
    /// The size the remote PTY currently believes it has.
    private var announcedSize: TerminalSize?
    private var currentState: ConnectionState = .idle

    /// Each access returns an independent stream, so the terminal emulator and
    /// the UI can both observe the session without stealing events from one another.
    public nonisolated var events: AsyncStream<TerminalEvent> { continuation.subscribe() }

    public nonisolated let output = OutputBuffer()

    private nonisolated let continuation: EventBroadcaster
    private nonisolated let diagnostics: DiagnosticSink

    /// Verbosity this connection was created with (0 = off, 1–3 = `ssh -v` … `-vvv`).
    public nonisolated var verbosity: Int { diagnostics.verbosity }

    public var state: ConnectionStateBox { ConnectionStateBox(currentState) }

    /// - Parameters:
    ///   - hostKeyApprover: asked to confirm a first-seen host key. Without one,
    ///     unknown hosts are refused.
    ///   - keyboardInteractive: asked for one-time codes and other keyboard-interactive
    ///     answers (TOTP, Duo, PAM). Without one, servers that need them can't be used.
    ///   - recorder: receives the session's output and input for logging.
    ///   - jumpHops: intermediate hosts to tunnel through, in dial order.
    ///     Each is authenticated and host-key checked on its own.
    ///   - verbosity: emit `debug1`…`debug3` diagnostics as ``TerminalEvent/diagnostic(_:)``,
    ///     like `ssh -v`, `-vv`, `-vvv`. Secrets are never included.
    public init(
        target: ConnectionTarget,
        credentials: SSHCredentials,
        hostKeyStore: any HostKeyStore,
        hostKeyApprover: HostKeyApprover? = nil,
        keyboardInteractive: KeyboardInteractiveResponder? = nil,
        jumpHops: [JumpHop] = [],
        recorder: (any TerminalRecorder)? = nil,
        verbosity: Int = 0,
        group: EventLoopGroup = SSHEventLoopGroupProvider.shared
    ) {
        let broadcaster = EventBroadcaster()
        self.continuation = broadcaster
        self.diagnostics = DiagnosticSink(verbosity: verbosity, label: target.displayName) { entry in
            broadcaster.yield(.diagnostic(entry))
        }
        self.target = target
        self.credentials = credentials
        self.jumpHops = jumpHops
        self.hostKeyStore = hostKeyStore
        self.hostKeyApprover = hostKeyApprover
        self.keyboardInteractive = keyboardInteractive
        self.recorder = recorder
        self.group = group
        if let recorder {
            output.setTap { recorder.recordOutput($0) }
        }
    }

    deinit {
        continuation.finish()
    }

    // MARK: Recording

    /// Starts recording a connection that is already up, from this moment on. The recording opens with the
    /// terminal's current size so a replay starts at the right shape. Replaces any recorder already running.
    public func startRecording(_ newRecorder: any TerminalRecorder) {
        recorder?.recordFinished()
        recorder = newRecorder
        output.setTap { newRecorder.recordOutput($0) }
        let size = announcedSize ?? currentSize
        newRecorder.recordResize(columns: size.columns, rows: size.rows)
    }

    /// Stops recording and seals the recording file. The connection carries on.
    public func stopRecording() {
        output.setTap(nil)
        recorder?.recordFinished()
        recorder = nil
    }

    // MARK: State

    private func transition(to newState: ConnectionState) {
        guard newState != currentState else { return }
        diagnostics.log(3, "state: \(currentState) -> \(newState)")
        // How a connection ended is the first thing to know when it did not work.
        if case .disconnected(let reason) = newState {
            let host = "\(target.username)@\(target.hostname):\(target.port)"
            if reason == .userInitiated {
                CerberusLog.info("connection", "\(host) closed by the user")
            } else {
                CerberusLog.error("connection", "\(host) disconnected", ConnectionEndError(reason: reason))
            }
        }
        currentState = newState
        continuation.yield(.stateChanged(newState))
    }

    /// Host-key verification finished successfully; authentication is now underway.
    private func hostKeyAccepted() {
        if currentState == .verifyingHostKey { transition(to: .authenticating) }
    }

    // MARK: Connect

    /// Dials, verifies the host key, authenticates, and opens a shell.
    ///
    /// - Parameter initialSize: the viewport size, if known now. A size reported
    ///   earlier through ``resize(to:)`` is otherwise used.
    /// - Parameter openShell: `false` signs in and stops there, with no terminal channel: the
    ///   connection exists to carry port forwards and ends when they are done.
    public func connect(initialSize: TerminalSize? = nil, openShell: Bool = true) async throws {
        switch currentState {
        case .idle:
            break
        case .disconnected:
            throw SSHError.connectionConsumed
        default:
            throw SSHError.alreadyConnected
        }
        // A server may need only a one-time code, which is asked for when it comes up.
        guard !credentials.isEmpty || keyboardInteractive != nil else { throw SSHError.noCredentials }

        if let initialSize { currentSize = initialSize }
        diagnostics.log(1, "Connecting to \(target.hostname) port \(target.port) as \(target.username)")
        diagnostics.log(2, "connect timeout \(target.connectTimeout), handshake timeout \(target.handshakeTimeout)")
        diagnostics.log(2, "credentials: \(Self.describe(credentials))")
        transition(to: .connecting)
        if diagnostics.verbosity >= 2 { Task { await self.logServerOffer() } }

        let hops = jumpHops + [JumpHop(target: target, credentials: credentials)]
        var currentGate: AuthGate?
        var currentRecorder: FailureRecorder?
        var failingHop = 0

        do {
            var previous: (channel: Channel, handler: NIOLoopBound<NIOSSHHandler>)?

            for (index, hop) in hops.enumerated() {
                failingHop = index
                let isTarget = index == hops.count - 1
                let sink = hops.count > 1 ? diagnostics.scoped("hop \(index + 1)/\(hops.count): ") : diagnostics
                if hops.count > 1 {
                    sink.log(1, "\(isTarget ? "Connecting to target" : "Connecting to jump host") \(hop.target.hostname) port \(hop.target.port) as \(hop.target.username)")
                }

                let recorder = FailureRecorder()
                let gate = AuthGate(
                    loop: group.next(),
                    timeout: .nanoseconds(Self.nanoseconds(hop.target.handshakeTimeout))
                )
                currentGate = gate
                currentRecorder = recorder
                let security = makeSecurity(for: hop, gate: gate, recorder: recorder, sink: sink)

                let channel: Channel
                if let previous {
                    channel = try await openTunnel(to: hop, through: previous.channel, handler: previous.handler, security: security, gate: gate, sink: sink)
                } else {
                    channel = try await openTransport(to: hop, security: security, gate: gate, sink: sink)
                }
                transportChannels.append(channel)

                if index == 0 {
                    transition(to: .verifyingHostKey)
                    diagnostics.log(1, "SSH transport established; exchanging keys")
                }
                gate.arm()
                try await gate.future.get()

                let loop = channel.eventLoop
                let handler = try await channel.pipeline.handler(type: NIOSSHHandler.self)
                    .map { NIOLoopBound($0, eventLoop: loop) }.get()
                previous = (channel, handler)
                if !isTarget { sink.log(1, "Jump host authenticated; tunnelling to the next hop") }
            }

            guard let final = previous else { throw SSHError.noCredentials }
            let channel = final.channel
            let handler = final.handler
            targetHandler = handler

            transition(to: .authenticated)

            guard openShell else {
                // A tunnel-only connection: no pty and no shell, just the authenticated transport.
                transition(to: .active)
                diagnostics.log(1, "Signed in; no shell was asked for (port forwarding only)")
                watchForClose(session: nil, transports: transportChannels)
                startKeepAlive()
                return
            }

            diagnostics.log(1, "Opening a session channel")
            let session = try await openSessionChannel(on: channel, using: handler)
            sessionChannel = session

            transition(to: .channelOpen)
            diagnostics.log(1, "channel 0: open confirmed")
            try await requestShell(on: session)

            transition(to: .active)
            diagnostics.log(1, "Entering interactive session")
            watchForClose(session: session, transports: transportChannels)
            startKeepAlive()

            // The view may have resized while the handshake was in flight.
            try await announceSizeIfNeeded()

            if let command = target.initialCommand, !command.isEmpty {
                diagnostics.log(2, "Sending initial command (\(command.utf8.count) bytes)")
                try await send(Array("\(command)\n".utf8))
            }
        } catch {
            currentGate?.fail(error)
            var cause = currentRecorder?.firstError ?? error
            if let nio = cause as? NIOSSHError, nio.type == .keyExchangeNegotiationFailure {
                cause = await explainNegotiationFailure(hop: hops[failingHop], isFirst: failingHop == 0)
            }
            if hops.count > 1, failingHop < hops.count - 1 || failingHop > 0 {
                diagnostics.log(1, "Failed at hop \(failingHop + 1) of \(hops.count) (\(hops[failingHop].target.hostname))")
            }
            let reason = Self.disconnectReason(for: cause)
            diagnostics.log(1, "Connection failed: \(Self.message(for: cause))")
            transition(to: .disconnected(reason: reason))
            continuation.yield(.failed(message: Self.message(for: cause)))
            await teardown()
            throw cause
        }
    }

    private static func describe(_ credentials: SSHCredentials) -> String {
        var parts: [String] = []
        if let key = credentials.privateKey { parts.append("key \(key.algorithm) \(key.fingerprintSHA256)") }
        if let agent = credentials.agent { parts.append("ssh-agent at \(agent.socketPath)" + (agent.keyFingerprint.map { ", key \($0)" } ?? ", any key")) }
        if let password = credentials.password, !password.isEmpty { parts.append("password") }
        if credentials.allowsNoAuthentication { parts.append("no authentication") }
        return parts.isEmpty ? "none" : parts.joined(separator: ", ")
    }

    /// `-vv`: read the server's advertised algorithms over a separate, unauthenticated
    /// connection, since NIOSSH does not expose the negotiation. This is one extra TCP
    /// connection to the server, so it is off at `-v`.
    private func logServerOffer() async {
        guard let server = await ServerAlgorithmProbe.fetch(host: target.hostname, port: target.port) else {
            diagnostics.log(2, "Could not read the server's algorithm list (probe connection failed)")
            return
        }
        diagnostics.log(1, "Remote identification: \(server.identification) (read on a separate probe connection)")
        diagnostics.log(2, "peer server KEXINIT kex: \(server.keyExchange.joined(separator: ","))")
        diagnostics.log(2, "peer server KEXINIT host key: \(server.hostKeys.joined(separator: ","))")
        diagnostics.log(2, "peer server KEXINIT ciphers: \(server.ciphers.joined(separator: ","))")
        let usable = { (ours: Set<String>, theirs: [String]) in theirs.filter { ours.contains($0) } }
        diagnostics.log(2, "usable kex: \(usable(SupportedAlgorithms.keyExchange, server.keyExchange).joined(separator: ","))")
        diagnostics.log(2, "usable host key: \(usable(SupportedAlgorithms.hostKeys, server.hostKeys).joined(separator: ","))")
        diagnostics.log(2, "usable ciphers: \(usable(SupportedAlgorithms.ciphers, server.ciphers).joined(separator: ","))")
        for reason in SupportedAlgorithms.incompatibilities(of: server) {
            diagnostics.log(1, "No common algorithm — \(reason)")
        }
    }

    /// NIOSSH reports a failed negotiation as a bare `keyExchangeNegotiationFailure`.
    /// Ask the server what it offers so the user learns *why*, and what to change.
    private func explainNegotiationFailure(hop: JumpHop, isFirst: Bool) async -> SSHError {
        let generic = "\(isFirst ? "The server" : "The host \(hop.target.hostname) behind the jump host") and CerberusSSH have no key-exchange, host-key or cipher algorithm in common."
        // A host behind a jump host can't be probed directly: it isn't reachable from here.
        guard isFirst, let server = await ServerAlgorithmProbe.fetch(host: hop.target.hostname, port: hop.target.port) else {
            return .incompatibleServer(generic)
        }
        let reasons = SupportedAlgorithms.incompatibilities(of: server)
        return .incompatibleServer(reasons.isEmpty ? generic : reasons.joined(separator: "\n"))
    }

    private static func nanoseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1_000_000_000 + parts.attoseconds / 1_000_000_000
    }

    /// Verifier and authenticator for one hop. Built here, handed to the channel's
    /// initializer, which assembles the (non-Sendable) SSH configuration on its loop.
    private struct HopSecurity: @unchecked Sendable {
        var verifier: TOFUHostKeyVerifier
        var authDelegate: CredentialAuthDelegate
    }

    private func makeSecurity(for hop: JumpHop, gate: AuthGate, recorder: FailureRecorder, sink: DiagnosticSink) -> HopSecurity {
        let emit: @Sendable (TerminalEvent) -> Void = { [continuation] event in
            continuation.yield(event)
        }

        // Pause the handshake watchdog while a human decides about the host key.
        var approver: HostKeyApprover?
        if let base = hostKeyApprover {
            approver = { @Sendable (prompt: HostKeyPrompt) async -> Bool in
                gate.disarm()
                let trusted = await base(prompt)
                gate.arm()
                return trusted
            }
        }

        let verifier = TOFUHostKeyVerifier(
            hostPattern: hop.target.hostKeyPattern,
            store: hostKeyStore,
            approver: approver,
            onDecision: { [weak self, continuation] decision in
                continuation.yield(.hostKeyDecision(decision))
                switch decision {
                case .trustedOnFirstUse, .matchedPinnedKey:
                    Task { await self?.hostKeyAccepted() }
                default:
                    break
                }
            },
            onFailure: { recorder.record($0) },
            diagnostics: sink
        )

        // Same for a one-time code: typing it can take longer than the handshake allows.
        var responder: KeyboardInteractiveResponder?
        if let base = keyboardInteractive {
            responder = { @Sendable (prompt: KeyboardInteractivePrompt) async -> [String]? in
                gate.disarm()
                let answers = await base(prompt)
                gate.arm()
                return answers
            }
        }

        let authDelegate = CredentialAuthDelegate(
            username: hop.target.username,
            credentials: hop.credentials,
            onAttempt: { description in
                emit(.authenticationAttempt(description))
            },
            onFailure: { recorder.record($0) },
            diagnostics: sink,
            keyboardInteractive: responder,
            hostDescription: "\(hop.target.username)@\(hop.target.hostname)"
        )
        return HopSecurity(verifier: verifier, authDelegate: authDelegate)
    }

    /// The handlers that run one SSH client handshake on a channel. Built on the
    /// channel's event loop because `SSHClientConfiguration` is not Sendable.
    private nonisolated func sshHandlers(
        security: HopSecurity,
        gate: AuthGate,
        sink: DiagnosticSink,
        allocator: ByteBufferAllocator
    ) -> [any ChannelHandler] {
        let emit: @Sendable (TerminalEvent) -> Void = { [continuation] event in
            continuation.yield(event)
        }
        var configuration = SSHClientConfiguration(
            userAuthDelegate: security.authDelegate,
            serverAuthDelegate: security.verifier
        )
        // AES-GCM is offered first; the older ciphers are there for servers that have no GCM.
        configuration.transportProtectionSchemes += LegacyTransportProtection.schemes
        return [
            NIOSSHHandler(
                role: .client(configuration),
                allocator: allocator,
                // The server opens channels back to us for remote (-R) forwards.
                inboundChildChannelInitializer: remoteForwardInitializer(table: remoteTable, diagnostics: sink)
            ),
            TransportEventHandler(gate: gate, emit: emit, diagnostics: sink),
        ]
    }

    private func openTransport(to hop: JumpHop, security: HopSecurity, gate: AuthGate, sink: DiagnosticSink) async throws -> Channel {
        sink.log(3, "socket options: SO_KEEPALIVE=1 TCP_NODELAY=1")
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(.socketOption(.so_keepalive), value: 1)
            .channelOption(.socketOption(.tcp_nodelay), value: 1)
            .connectTimeout(.nanoseconds(Self.nanoseconds(hop.target.connectTimeout)))
            .channelInitializer { [self] channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(
                        sshHandlers(security: security, gate: gate, sink: sink, allocator: channel.allocator)
                    )
                }
            }

        return try await bootstrap.connect(host: hop.target.hostname, port: hop.target.port).get()
    }

    /// Opens a `direct-tcpip` channel through `parent` and starts a second SSH
    /// handshake inside it.
    private func openTunnel(
        to hop: JumpHop,
        through parent: Channel,
        handler: NIOLoopBound<NIOSSHHandler>,
        security: HopSecurity,
        gate: AuthGate,
        sink: DiagnosticSink
    ) async throws -> Channel {
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let channelType = SSHChannelType.directTCPIP(
            .init(targetHost: hop.target.hostname, targetPort: hop.target.port, originatorAddress: originator)
        )
        let timeout = TimeAmount.nanoseconds(Self.nanoseconds(hop.target.connectTimeout))
        sink.log(2, "opening direct-tcpip channel to \(hop.target.hostname):\(hop.target.port)")

        let loop = parent.eventLoop
        let opened: EventLoopFuture<Channel> = loop.flatSubmit { [self] in
            let promise = loop.makePromise(of: Channel.self)
            handler.value.createChannel(promise, channelType: channelType) { child, _ in
                child.eventLoop.makeCompletedFuture {
                    let handlers: [any ChannelHandler] = [SSHDataAdapter()]
                        + self.sshHandlers(security: security, gate: gate, sink: sink, allocator: child.allocator)
                    try child.pipeline.syncOperations.addHandlers(handlers)
                }
            }
            return bounded(promise.futureResult, on: loop, after: timeout)
        }
        do {
            return try await opened.get()
        } catch let error as NIOSSHError where error.type == .channelSetupRejected {
            throw SSHError.underlying(
                "The previous host could not open a connection to \(hop.target.hostname) port \(hop.target.port). "
                + "Check the address, and that the jump host allows TCP forwarding."
            )
        }
    }

    private func openSessionChannel(
        on channel: Channel,
        using handler: NIOLoopBound<NIOSSHHandler>
    ) async throws -> Channel {
        let emit: @Sendable (TerminalEvent) -> Void = { [continuation] event in
            continuation.yield(event)
        }
        let output = output
        let diagnostics = diagnostics

        return try await channel.eventLoop.flatSubmit {
            let promise = channel.eventLoop.makePromise(of: Channel.self)
            handler.value.createChannel(promise, channelType: .session) { child, channelType in
                guard case .session = channelType else {
                    return child.eventLoop.makeFailedFuture(
                        SSHError.channelRejected("unexpected channel type \(channelType)")
                    )
                }
                // Reads are demand-driven so the server is throttled, not overrun.
                return child.setOption(ChannelOptions.autoRead, value: false).flatMapThrowing {
                    let terminal = TerminalChannelHandler(output: output, emit: emit, diagnostics: diagnostics)
                    try child.pipeline.syncOperations.addHandler(terminal)
                    output.connect(
                        wake: { emit(.outputAvailable) },
                        resume: { child.eventLoop.execute { terminal.resumeReading() } }
                    )
                }
            }
            return promise.futureResult
        }.get()
    }

    private func requestShell(on session: Channel) async throws {
        let size = currentSize
        diagnostics.log(1, "channel 0: requesting pty (\(target.terminalType), \(size.columns)x\(size.rows))")
        diagnostics.log(2, "channel 0: pty pixel size \(size.pixelWidth)x\(size.pixelHeight)")
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: target.terminalType,
            terminalCharacterWidth: size.columns,
            terminalRowHeight: size.rows,
            terminalPixelWidth: size.pixelWidth,
            terminalPixelHeight: size.pixelHeight,
            terminalModes: SSHTerminalModes([:])
        )
        try await session.triggerUserOutboundEvent(pty)
        announcedSize = size
        recorder?.recordResize(columns: size.columns, rows: size.rows)

        for (name, value) in target.environment.sorted(by: { $0.key < $1.key }) {
            let request = SSHChannelRequestEvent.EnvironmentRequest(
                wantReply: false,
                name: name,
                value: value
            )
            diagnostics.log(2, "channel 0: sending environment variable \(name)")
            do { try await session.triggerUserOutboundEvent(request) } catch {
                diagnostics.log(1, "could not send environment variable \(name): \(error)")
                CerberusLog.warning("connection", "could not send environment variable \(name): \(CerberusLog.describe(error))")
            }
        }

        diagnostics.log(1, "channel 0: requesting shell")
        try await session.triggerUserOutboundEvent(
            SSHChannelRequestEvent.ShellRequest(wantReply: true)
        )
    }

    /// Publishes a disconnect when the session, or any transport in the chain, closes.
    private func watchForClose(session: Channel?, transports: [Channel]) {
        if let closed = session?.closeFuture {
            Task { [weak self] in
                _ = try? await closed.get()
                await self?.handleRemoteClose()
            }
        }
        for transport in transports {
            Task { [weak self] in
                _ = try? await transport.closeFuture.get()
                await self?.handleRemoteClose()
            }
        }
    }

    private func handleRemoteClose() async {
        switch currentState {
        case .disconnected:
            return
        default:
            transition(to: .disconnected(reason: .remoteClosed))
            await teardown()
        }
    }

    // MARK: Port forwarding

    /// `-L`: listens locally and tunnels each connection to `destinationHost:port`
    /// through the SSH server. Returns an id for ``stopForward(_:)``.
    @discardableResult
    public func startLocalForward(
        bindAddress: String = "127.0.0.1",
        bindPort: Int,
        destinationHost: String,
        destinationPort: Int
    ) async throws -> UUID {
        try await startForward(
            kind: .local(destinationHost: destinationHost, destinationPort: destinationPort),
            bindAddress: bindAddress, bindPort: bindPort
        )
    }

    /// `-D`: a local SOCKS5 proxy whose connections are tunnelled through the server.
    @discardableResult
    public func startDynamicForward(bindAddress: String = "127.0.0.1", bindPort: Int) async throws -> UUID {
        try await startForward(kind: .dynamic, bindAddress: bindAddress, bindPort: bindPort)
    }

    private func startForward(kind: ForwardStatus.Kind, bindAddress: String, bindPort: Int) async throws -> UUID {
        guard currentState.isLive, let handler = targetHandler, let transport = transportChannels.last else {
            throw SSHError.notConnected
        }
        let listener = ForwardListener(kind: kind, bindAddress: bindAddress, handler: handler)
        do {
            try await listener.bind(on: transport.eventLoop, port: bindPort)
        } catch {
            diagnostics.log(1, "Port forward on \(bindAddress):\(bindPort) failed: \(error)")
            throw SSHError.underlying("Could not listen on \(bindAddress):\(bindPort): \(error)")
        }
        forwards[listener.id] = listener
        diagnostics.log(1, "Forwarding \(listener.status.summary)")
        return listener.id
    }

    /// `-R`: asks the server to listen on `bindAddress:bindPort` (port 0 lets it choose) and
    /// tunnel each connection back to `destinationHost:destinationPort` on this Mac.
    @discardableResult
    public func startRemoteForward(
        bindAddress: String = "127.0.0.1",
        bindPort: Int,
        destinationHost: String,
        destinationPort: Int
    ) async throws -> UUID {
        guard currentState.isLive, let handler = targetHandler, let transport = transportChannels.last else {
            throw SSHError.notConnected
        }
        let loop = transport.eventLoop
        let reply = loop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
        loop.execute { handler.value.sendTCPForwardingRequest(.listen(host: bindAddress, port: bindPort), promise: reply) }

        let response: GlobalRequest.TCPForwardingResponse?
        do {
            response = try await bounded(reply.futureResult, on: loop, after: .seconds(15)).get()
        } catch {
            let refused = (error as? NIOSSHError)?.type == .globalRequestRefused
            diagnostics.log(1, "Remote forward on \(bindAddress):\(bindPort) failed: \(error)")
            throw SSHError.underlying(
                refused
                    ? "The server would not listen on \(bindAddress):\(bindPort). It may forbid forwarding (AllowTcpForwarding), the port may be taken, or the address may need GatewayPorts."
                    : "Could not set up the remote forward: \(error)"
            )
        }
        let port = response?.boundPort ?? bindPort
        guard port > 0 else { throw SSHError.underlying("The server did not say which port it is listening on.") }

        let forward = RemoteForward(
            bindAddress: bindAddress, boundPort: port, destinationHost: destinationHost, destinationPort: destinationPort
        )
        remoteTable.add(forward)
        remoteForwards[forward.id] = forward
        diagnostics.log(1, "Forwarding \(forward.status.summary)")
        return forward.id
    }

    public func stopForward(_ id: UUID) async {
        if let remote = remoteForwards.removeValue(forKey: id) {
            remoteTable.remove(remote)
            diagnostics.log(1, "Stopped forwarding \(remote.status.summary)")
            if let handler = targetHandler, let transport = transportChannels.last {
                transport.eventLoop.execute {
                    handler.value.sendTCPForwardingRequest(.cancel(host: remote.bindAddress, port: remote.boundPort), promise: nil)
                }
            }
            return
        }
        guard let listener = forwards.removeValue(forKey: id) else { return }
        diagnostics.log(1, "Stopped forwarding \(listener.status.summary)")
        await listener.close()
    }

    /// Live status of every active forward, including byte counters.
    public func forwardStatuses() -> [ForwardStatus] {
        (forwards.values.map(\.status) + remoteForwards.values.map(\.status)).sorted { $0.boundPort < $1.boundPort }
    }

    // MARK: Keepalive

    /// Probe every `keepAliveInterval` seconds; three missed replies mean
    /// the connection is dead.
    ///
    /// NIOSSH offers no generic keepalive, so this sends a `cancel-tcpip-forward`
    /// global request for a port that was never forwarded. A server must answer every
    /// global request that asks for a reply, with *failure* here; any answer proves
    /// the peer is alive, and only silence counts as a miss.
    private func startKeepAlive() {
        let interval = target.keepAliveInterval
        guard interval > 0 else { return }
        keepAliveTask = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                let alive = await self.probeAlive(timeout: .seconds(interval))
                if Task.isCancelled { return }
                misses = alive ? 0 : misses + 1
                await self.keepAliveResult(alive: alive, misses: misses)
                if misses >= 3 {
                    await self.declareDead()
                    return
                }
            }
        }
    }

    private func keepAliveResult(alive: Bool, misses: Int) {
        diagnostics.log(3, alive ? "keepalive: reply received" : "keepalive: no reply (\(misses) of 3)")
    }

    private func declareDead() async {
        guard !currentState.isDisconnected else { return }
        diagnostics.log(1, "Keepalive: no reply for three intervals; treating the connection as lost")
        transition(to: .disconnected(reason: .keepAliveFailed))
        await teardown()
    }

    /// One keepalive round trip. `true` for any reply (including a refusal).
    private func probeAlive(timeout: Duration) async -> Bool {
        guard let handler = targetHandler, let channel = transportChannels.last else { return false }
        let loop = channel.eventLoop
        let ticks = TimeAmount.nanoseconds(Self.nanoseconds(timeout))
        let answered = loop.makePromise(of: Bool.self)
        let once = OneShot()

        let timer = loop.scheduleTask(in: ticks) {
            if once.claim() { answered.succeed(false) }
        }
        loop.execute {
            let reply = loop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
            handler.value.sendTCPForwardingRequest(.cancel(host: "127.0.0.1", port: 0), promise: reply)
            reply.futureResult.whenComplete { result in
                timer.cancel()
                guard once.claim() else { return }
                switch result {
                case .success: answered.succeed(true)
                case .failure(let error):
                    // A refusal is an answer; anything else means the link is gone.
                    answered.succeed((error as? NIOSSHError)?.type == .globalRequestRefused)
                }
            }
        }
        return (try? await answered.futureResult.get()) ?? false
    }

    // MARK: TerminalTransport

    public func send(_ bytes: [UInt8]) async throws {
        guard let session = sessionChannel, currentState.isLive else {
            throw SSHError.notConnected
        }
        recorder?.recordInput(bytes)
        var buffer = session.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await session.writeAndFlush(buffer).get()
    }

    /// A way to run commands on this connection (used for servers with no SFTP).
    public nonisolated var executor: ConnectionExecutor { ConnectionExecutor(connection: self) }

    /// Starts an SFTP session on this connection: a second channel, no second login. A
    /// connection made with `openShell: false` carries nothing else, which is how a file tab uses it.
    public func openSFTP(timeout: Duration = .seconds(15)) async throws -> SFTPClient {
        guard currentState.isLive, let handler = targetHandler, let transport = transportChannels.last else {
            throw SSHError.notConnected
        }
        diagnostics.log(1, "Opening the SFTP subsystem")
        let pipe = try await openSFTPChannel(on: transport, using: handler, timeout: timeout)
        do {
            return try await SFTPClient.start(over: pipe, timeout: timeout)
        } catch {
            await pipe.close()
            throw error
        }
    }

    /// Runs `command` on the server in a channel of its own (no second login).
    func openExec(_ command: String, timeout: Duration = .seconds(15)) async throws -> any RemoteProcess {
        guard currentState.isLive, let handler = targetHandler, let transport = transportChannels.last else {
            throw SSHError.notConnected
        }
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        let shared = ExecChannelHandler.Shared()
        let channel = try await transport.eventLoop.flatSubmit {
            let promise = transport.eventLoop.makePromise(of: Channel.self)
            handler.value.createChannel(promise, channelType: .session) { child, channelType in
                guard case .session = channelType else {
                    return child.eventLoop.makeFailedFuture(SSHError.channelRejected("unexpected channel type \(channelType)"))
                }
                return child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(ExecChannelHandler(stdout: continuation, shared: shared))
                }
            }
            return promise.futureResult
        }.get()
        // A command's end of output arrives before its exit status; keep the channel open for the status.
        _ = try? await channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).get()
        do {
            let answered = channel.eventLoop.makePromise(of: Void.self)
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true), promise: answered)
            try await bounded(answered.futureResult, on: channel.eventLoop, after: .nanoseconds(Self.nanoseconds(timeout))).get()
        } catch {
            await Self.close(channel, within: .seconds(1))
            throw SSHError.underlying("\(target.displayName) did not run the command.")
        }
        return SSHExecStream(channel: channel, stream: stream, shared: shared)
    }

    private func openSFTPChannel(on transport: Channel, using handler: NIOLoopBound<NIOSSHHandler>, timeout: Duration) async throws -> SFTPChannelTransport {
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        let channel = try await transport.eventLoop.flatSubmit {
            let promise = transport.eventLoop.makePromise(of: Channel.self)
            handler.value.createChannel(promise, channelType: .session) { child, channelType in
                guard case .session = channelType else {
                    return child.eventLoop.makeFailedFuture(SSHError.channelRejected("unexpected channel type \(channelType)"))
                }
                return child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(SFTPChannelHandler(incoming: continuation))
                }
            }
            return promise.futureResult
        }.get()

        do {
            // A server may refuse the request or never answer it: bound the wait (on the event loop, since
            // a NIO future cannot be cancelled and a task group would wait for it).
            let answered = channel.eventLoop.makePromise(of: Void.self)
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true), promise: answered)
            try await bounded(answered.futureResult, on: channel.eventLoop, after: .nanoseconds(Self.nanoseconds(timeout))).get()
        } catch {
            await Self.close(channel, within: .seconds(1))
            throw SSHError.underlying("\(target.displayName) did not start its SFTP service. It may be switched off in the server's sshd_config (the Subsystem sftp line).")
        }
        return SFTPChannelTransport(channel: channel, incoming: stream)
    }

    /// Records the viewport size, and tells the remote PTY once the session is live.
    public func resize(to size: TerminalSize) async throws {
        currentSize = size
        try await announceSizeIfNeeded()
    }

    private func announceSizeIfNeeded() async throws {
        guard let session = sessionChannel, currentState.isLive else { return }
        guard announcedSize != currentSize else { return }
        let size = currentSize
        announcedSize = size
        recorder?.recordResize(columns: size.columns, rows: size.rows)
        diagnostics.log(2, "channel 0: window change \(size.columns)x\(size.rows)")
        let request = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: size.columns,
            terminalRowHeight: size.rows,
            terminalPixelWidth: size.pixelWidth,
            terminalPixelHeight: size.pixelHeight
        )
        try await session.triggerUserOutboundEvent(request)
    }

    public func disconnect() async {
        guard !isFullyDisconnected else { return }
        if case .disconnected = currentState {} else {
            transition(to: .disconnected(reason: .userInitiated))
        }
        await teardown()
    }

    private var isFullyDisconnected: Bool {
        if case .disconnected = currentState { return transportChannels.isEmpty }
        return false
    }

    /// Closes both channels without ever waiting on the server indefinitely.
    ///
    /// A graceful SSH channel close needs the peer to answer, and a server that is
    /// busy, wedged or still starting its shell may not. The transport is closed
    /// regardless, which tears down the TCP connection and everything on it.
    private func teardown() async {
        diagnostics.log(2, "Closing the session channel, then the transport chain")
        keepAliveTask?.cancel()
        keepAliveTask = nil
        let listeners = Array(forwards.values)
        forwards = [:]
        for listener in listeners { await listener.close() }
        remoteForwards = [:]
        remoteTable.removeAll()
        targetHandler = nil
        if let session = sessionChannel {
            sessionChannel = nil
            await Self.close(session, within: .seconds(1))
        }
        // Innermost first: a tunnel can't outlive the channel it runs through.
        let chain = transportChannels
        transportChannels = []
        for transport in chain.reversed() {
            await Self.close(transport, within: .seconds(2))
        }
        diagnostics.log(1, "Connection closed")
        recorder?.recordFinished()
        continuation.finish()
    }

    private static func close(_ channel: Channel, within timeout: TimeAmount) async {
        let loop = channel.eventLoop
        let finished = OneShot()
        let done = loop.makePromise(of: Void.self)
        let timer = loop.scheduleTask(in: timeout) {
            if finished.claim() { done.succeed(()) }
        }
        channel.close().whenComplete { _ in
            timer.cancel()
            if finished.claim() { done.succeed(()) }
        }
        try? await done.futureResult.get()
    }

    // MARK: Error mapping

    static func disconnectReason(for error: Error) -> DisconnectReason {
        switch error {
        case SSHError.hostKeyMismatch(let pattern, let expected, let actual):
            return .hostKeyMismatch(pattern: pattern, expected: expected, actual: actual)
        case SSHError.hostKeyRevoked, SSHError.hostKeyDeclined:
            return .hostKeyRejected
        case SSHError.allAuthenticationMethodsExhausted, SSHError.noCredentials,
             SSHError.authenticationCancelled:
            return .authenticationFailed(message(for: error))
        case SSHError.incompatibleServer(let detail):
            return .incompatibleServer(detail)
        case SSHError.timedOut:
            return .timedOut
        case ChannelError.connectTimeout:
            return .timedOut
        default:
            return .transportError(message(for: error))
        }
    }

    static func message(for error: Error) -> String {
        if let sshError = error as? SSHError { return sshError.description }
        if let vaultError = error as? VaultError { return vaultError.description }
        return String(describing: error)
    }
}

/// A connection's end, as an error value for the app log.
struct ConnectionEndError: Error, CustomStringConvertible {
    let reason: DisconnectReason
    var description: String { "reason: \(reason)" }
}
