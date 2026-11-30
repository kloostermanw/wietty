import HummingbirdWebSocket
import NIOCore

/// The messages of one WebSocket, put together from its frames, with every size
/// measured in the bytes that came over the socket.
///
/// The library's own `messages(maxSize:)` cannot serve the two routes of
/// `RemoteServer`. It hands a text over as a `String`, and with UTF-8 validation off
/// a byte that is no UTF-8 becomes three in it, so the size of a text frame cannot be
/// read back from what it hands over. And it reports a message that is too large by
/// throwing an error whose code this module cannot read, so a caller cannot answer
/// it with a close of its own choosing.
///
/// What the library still does underneath: it answers pings, takes pongs and close
/// frames, and ends the stream at the peer's close.
struct SocketMessages {
    enum Next {
        case message(WebSocketMessage)
        /// One frame was above `maxFrame`.
        case frameTooLarge
        /// The frames of one message came to more than `maxMessage`.
        case messageTooLarge
        /// The peer closed, the socket failed, or the frames were out of order (a
        /// continuation with nothing before it, a new message inside another).
        case end
    }

    private var frames: WebSocketInboundStream.AsyncIterator
    private let maxFrame: Int
    private let maxMessage: Int

    init(_ inbound: WebSocketInboundStream, maxFrame: Int, maxMessage: Int) {
        frames = inbound.makeAsyncIterator()
        self.maxFrame = maxFrame
        self.maxMessage = maxMessage
    }

    mutating func next() async -> Next {
        var opcode: WebSocketDataFrame.Opcode?
        var bytes = ByteBuffer()
        while true {
            guard let frame = try? await frames.next() else { return .end }
            guard frame.data.readableBytes <= maxFrame else { return .frameTooLarge }
            switch (opcode, frame.opcode) {
            case (nil, .text), (nil, .binary):
                opcode = frame.opcode
                bytes = frame.data
            case (.some, .continuation):
                guard bytes.readableBytes + frame.data.readableBytes <= maxMessage else { return .messageTooLarge }
                var data = frame.data
                bytes.writeBuffer(&data)
            default:
                return .end
            }
            guard frame.fin else { continue }
            // As the library makes a text with validation off: bytes that are no
            // UTF-8 are replaced, not refused.
            return .message(opcode == .text ? .text(String(buffer: bytes)) : .binary(bytes))
        }
    }
}
