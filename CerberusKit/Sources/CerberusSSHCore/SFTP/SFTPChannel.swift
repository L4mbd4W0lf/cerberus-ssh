import Foundation
import CerberusModels
import NIOCore
import NIOSSH

/// Carries the bytes of an SSH `sftp` subsystem channel to and from an ``SFTPClient``.
///
/// Lives on its channel's event loop. Inbound data is handed to the client as it arrives; the
/// SSH window is managed by the library, and the client reads promptly, so nothing is held here.
final class SFTPChannelHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = Never
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let incoming: AsyncStream<[UInt8]>.Continuation

    init(incoming: AsyncStream<[UInt8]>.Continuation) { self.incoming = incoming }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        // Standard error from sftp-server is not part of the protocol stream.
        guard channelData.type == .channel, case .byteBuffer(let buffer) = channelData.data, buffer.readableBytes > 0 else { return }
        incoming.yield(Array(buffer.readableBytesView))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))), promise: promise)
    }

    func channelInactive(context: ChannelHandlerContext) {
        incoming.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // A closing connection also arrives here, which is not worth an error line.
        CerberusLog.warning("sftp", "the SFTP channel ended: \(CerberusLog.describe(error))")
        incoming.finish()
        context.close(promise: nil)
    }
}

struct SFTPChannelTransport: SFTPTransport {
    let channel: Channel
    let incoming: AsyncStream<[UInt8]>

    func send(_ bytes: [UInt8]) async throws {
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await channel.writeAndFlush(buffer).get()
    }

    /// A graceful close needs the server to answer; do not wait on one that will not.
    func close() async { _ = try? await bounded(channel.close(), on: channel.eventLoop, after: .seconds(1)).get() }
}
