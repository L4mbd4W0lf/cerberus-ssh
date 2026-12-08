import Foundation
import CerberusModels
import NIOCore
import NIOSSH

/// Carries an SSH `exec` channel: standard output as a stream, standard error kept as text, and the exit status.
final class ExecChannelHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = Never
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    /// What the event loop writes and the process object reads.
    final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var stderr: [UInt8] = []
        private var status: Int?
        func appendError(_ bytes: some Sequence<UInt8>) { lock.withLock { if stderr.count < 64 * 1024 { stderr.append(contentsOf: bytes) } } }
        func setStatus(_ value: Int) { lock.withLock { status = value } }
        var errorText: String { lock.withLock { String(decoding: stderr, as: UTF8.self) } }
        var exitStatus: Int? { lock.withLock { status } }
    }

    private let stdout: AsyncStream<[UInt8]>.Continuation
    private let shared: Shared

    init(stdout: AsyncStream<[UInt8]>.Continuation, shared: Shared) { self.stdout = stdout; self.shared = shared }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = channelData.data, buffer.readableBytes > 0 else { return }
        switch channelData.type {
        case .channel: stdout.yield(Array(buffer.readableBytesView))
        case .stdErr: shared.appendError(buffer.readableBytesView)
        default: break
        }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))), promise: promise)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let status = event as? SSHChannelRequestEvent.ExitStatus { shared.setStatus(Int(status.exitStatus)) }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        stdout.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        CerberusLog.warning("exec", "the exec channel ended: \(CerberusLog.describe(error))")
        stdout.finish()
        context.close(promise: nil)
    }
}

/// A command on a server over an SSH exec channel.
final class SSHExecStream: RemoteProcess, @unchecked Sendable {
    private let channel: Channel
    private let shared: ExecChannelHandler.Shared
    private var iterator: AsyncStream<[UInt8]>.Iterator

    init(channel: Channel, stream: AsyncStream<[UInt8]>, shared: ExecChannelHandler.Shared) {
        self.channel = channel; self.shared = shared; iterator = stream.makeAsyncIterator()
    }

    func write(_ bytes: [UInt8]) async throws {
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await channel.writeAndFlush(buffer).get()
    }

    func closeInput() async { _ = try? await bounded(channel.close(mode: .output), on: channel.eventLoop, after: .seconds(2)).get() }
    func read() async throws -> [UInt8]? { await iterator.next() }
    func errorText() async -> String { shared.errorText }
    func exitStatus() async -> Int? { shared.exitStatus }
    func close() async { _ = try? await bounded(channel.close(), on: channel.eventLoop, after: .seconds(1)).get() }
}

/// Runs commands on one connection, a channel each.
public struct ConnectionExecutor: RemoteExecuting {
    let connection: SSHConnection
    public init(connection: SSHConnection) { self.connection = connection }
    public func start(_ command: String) async throws -> any RemoteProcess { try await connection.openExec(command) }
}

public extension RemoteExecuting {
    /// Asks the server what it runs, over a channel of its own. Nil when it will not say (a router or an appliance that
    /// refuses commands), says something unrecognised, or takes longer than `timeout`; never throws, as the answer is a nicety.
    func detectSystem(timeout: Duration = .seconds(10)) async -> DetectedSystem? {
        guard let process = try? await start(DetectedSystem.probeCommand) else { return nil }
        let watchdog = Task { try await Task.sleep(for: timeout); await process.close() }
        defer { watchdog.cancel() }
        await process.closeInput()
        var output: [UInt8] = []
        while let chunk = try? await process.read(), output.count < 8 * 1024 { output += chunk }
        // cmd.exe has no `sh`: its complaint is on standard error and nothing is on standard output.
        var found = DetectedSystem.parse(probeOutput: String(decoding: output, as: UTF8.self))
        if found == nil, output.isEmpty { found = DetectedSystem.windowsProbeOutput(await process.errorText()) }
        await process.close()
        return found
    }
}
