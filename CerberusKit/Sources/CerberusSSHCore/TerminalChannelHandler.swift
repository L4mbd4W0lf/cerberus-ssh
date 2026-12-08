import Foundation
import CerberusModels
import NIOCore
import NIOSSH

/// Bridges an SSH session child channel to the terminal.
///
/// Lives entirely on its channel's event loop, so its state needs no
/// synchronisation. stdout and stderr are merged into a single byte stream, which
/// is what a PTY-backed shell expects.
///
/// Reads are demand-driven (`autoRead` is off): the handler asks for more data only
/// while ``OutputBuffer`` has room, and ``OutputBuffer`` calls back to resume once
/// the UI has drained it. Withholding reads withholds the SSH window adjustment, so
/// a flooding server is throttled rather than overrun.
final class TerminalChannelHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = Never
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let output: OutputBuffer
    private let emit: @Sendable (TerminalEvent) -> Void
    private let diagnostics: DiagnosticSink?

    private var received = 0
    private var context: ChannelHandlerContext?
    private var isStalled = false

    init(output: OutputBuffer, emit: @escaping @Sendable (TerminalEvent) -> Void, diagnostics: DiagnosticSink? = nil) {
        self.output = output
        self.emit = emit
        self.diagnostics = diagnostics
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isActive { context.read() }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }

    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        context.read()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = channelData.data else { return }
        switch channelData.type {
        case .channel, .stdErr:
            if buffer.readableBytes > 0 {
                received += buffer.readableBytes
                if !output.append(Array(buffer.readableBytesView)) {
                    isStalled = true
                    diagnostics?.log(3, "channel 0: output buffer full (\(output.count) bytes); pausing reads so the server is throttled")
                }
            }
        default:
            break
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.fireChannelReadComplete()
        if !isStalled { context.read() }
    }

    /// Resumes a stalled read. Must be called on the channel's event loop.
    func resumeReading() {
        guard isStalled else { return }
        isStalled = false
        diagnostics?.log(3, "channel 0: output drained; resuming reads")
        context?.read()
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(
            wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))),
            promise: promise
        )
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let status as SSHChannelRequestEvent.ExitStatus:
            diagnostics?.log(1, "channel 0: remote command exited with status \(status.exitStatus)")
            emit(.exit(status: status.exitStatus))
        case ChannelEvent.inputClosed:
            diagnostics?.log(2, "channel 0: received EOF")
        default:
            break
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        diagnostics?.log(2, "channel 0: closed; received \(received) bytes of terminal output")
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        diagnostics?.log(1, "channel 0: error: \(error)")
        CerberusLog.error("connection", "the terminal channel failed", error)
        emit(.failed(message: String(describing: error)))
        context.close(promise: nil)
    }
}
