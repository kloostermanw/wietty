import Foundation
import HummingbirdWebSocket
import NIOCore
import NIOWebSocket
import os
import WiettyShared

package extension ControlLog {
    static let remote = Logger(subsystem: "eu.kloosterman.wietty", category: "control")
}

/// What `RemoteServer` needs to serve the control channel: the state source and the
/// dispatcher `ServerRuntime` made, which the local socket's server has too, so both
/// transports answer from the same two objects.
///
/// A `RemoteServer` made without one has no control channel: it refuses the upgrade
/// of `WS /control` with a `protocol` in its query and answers 404 to
/// `GET /api/hello`, which is how a client tells a server from before the channel.
package struct RemoteControlChannel: Sendable {
    package var source: ControlStateSource
    package var dispatcher: ControlDispatcher
    /// How long one write may wait for the client. See `ControlWebSocket`.
    package var writeDeadline: Duration
    /// The bound on a connection's write queue, the one the local server has.
    package var maxMessagesWaiting: Int
    /// The version the route asks for in the query, names in the `hello` that answers
    /// another and reports from `GET /api/hello`. A test passes another number to stand
    /// for a server of a later version. The session itself speaks
    /// `ControlProtocol.version` whatever this says.
    package var version: Int

    package init(source: ControlStateSource, dispatcher: ControlDispatcher,
                 writeDeadline: Duration = .seconds(5),
                 maxMessagesWaiting: Int = LocalControlServer.maxMessagesWaiting,
                 version: Int = ControlProtocol.version) {
        self.source = source
        self.dispatcher = dispatcher
        self.writeDeadline = writeDeadline
        self.maxMessagesWaiting = maxMessagesWaiting
        self.version = version
    }
}

/// The control connections of one `RemoteServer`, so that its `stop()` can end every
/// session before it returns, as `LocalControlServer.stop()` does.
@MainActor
package final class ControlWebSocketConnections {
    /// How many sessions were made and how many were ended, over every run. For
    /// tests and logs.
    package private(set) var sessionsMade = 0
    package private(set) var sessionsEnded = 0
    /// The connections that are not over yet. For tests and logs.
    package var count: Int { live.count }

    private var live: [ObjectIdentifier: ControlWebSocketConnection] = [:]
    private var accepting = false

    func start() {
        accepting = true
    }

    /// Ends every session and drops every connection. An upgrade that arrives after
    /// this gets no session.
    func stop() {
        accepting = false
        for connection in Array(live.values) { connection.drop() }
    }

    fileprivate func begin(channel: any Channel, feed: AsyncStream<ControlWebSocketConnection.Outgoing>.Continuation,
                           control: RemoteControlChannel) -> ControlWebSocketConnection? {
        guard accepting else { return nil }
        let connection = ControlWebSocketConnection(channel: channel, feed: feed,
                                                    waitingLimit: control.maxMessagesWaiting, owner: self)
        live[ObjectIdentifier(connection)] = connection
        sessionsMade += 1
        connection.begin(source: control.source, dispatcher: control.dispatcher)
        return connection
    }

    fileprivate func ended(_ connection: ControlWebSocketConnection) {
        live[ObjectIdentifier(connection)] = nil
        sessionsEnded += 1
    }
}

/// One client of the control channel on `WS /control`, as the main actor sees it:
/// the session, the two counts that bound its write queue, and the frames on their
/// way to the session.
@MainActor
final class ControlWebSocketConnection {
    enum Outgoing: Sendable {
        /// One message, with its number among those handed to `write`.
        case text(number: Int, String)
        /// The session asked for the connection to be closed, behind what it wrote.
        case close
    }

    enum Inbound: Sendable {
        case message(ControlMessage)
        case unparsed(requestId: Int?)
    }

    private let channel: any Channel
    private let feed: AsyncStream<Outgoing>.Continuation
    private let waitingLimit: Int
    private weak var owner: ControlWebSocketConnections?
    private var session: ControlSession?
    private var over = false
    /// How many messages were handed to `write`.
    private var handed = 0
    /// The number of the last message the writer said it has written.
    private var writtenThrough = 0
    /// Frames read and not yet taken up by the session, oldest first.
    private var inHand: [Inbound] = []

    fileprivate init(channel: any Channel, feed: AsyncStream<Outgoing>.Continuation, waitingLimit: Int,
                     owner: ControlWebSocketConnections) {
        self.channel = channel
        self.feed = feed
        self.waitingLimit = waitingLimit
        self.owner = owner
    }

    fileprivate func begin(source: ControlStateSource, dispatcher: ControlDispatcher) {
        session = ControlSession(dispatcher: dispatcher, source: source,
                                 write: { [self] in write($0) },
                                 close: { [self] in feed.yield(.close) })
    }

    /// The session's `write`. Nothing here waits: the text goes into the writer's
    /// queue, which only the two counts bound.
    ///
    /// No size is checked. `ControlCodec.text(for:)` has no limit of its own, and
    /// none is needed on the way out: the source offers no part whose message is
    /// above `ControlProtocol.maxMessageSize`, and a response is a few hundred bytes.
    private func write(_ message: ControlMessage) {
        guard !over else { return }
        guard handed - writtenThrough < waitingLimit else {
            // A client that asks and does not read. It would not read a close frame either.
            ControlLog.remote.error("""
                more than \(self.waitingLimit, privacy: .public) messages were waiting to be written, closing
                """)
            drop()
            return
        }
        handed += 1
        feed.yield(.text(number: handed, ControlCodec.text(for: message)))
    }

    /// The writer has written every message up to `number`.
    fileprivate func wrote(through number: Int) {
        writtenThrough = max(writtenThrough, number)
        // A later message is still queued: its own hop tells.
        guard number == handed else { return }
        session?.writable()
    }

    /// One frame of the client, in the order the frames were read. It does not wait
    /// for a request to be answered, so the loop that reads the socket is never
    /// parked in a handler.
    fileprivate func take(_ frame: Inbound) {
        guard !over else { return }
        inHand.append(frame)
        // The hop takes the oldest frame in hand, so the order the hops run in does
        // not matter.
        Task { @MainActor in await deliverNext() }
    }

    private func deliverNext() async {
        guard !inHand.isEmpty, let session else { return }
        switch inHand.removeFirst() {
        case .message(let message): await session.receive(message)
        case .unparsed(let requestId): session.receiveUnparsed(requestId: requestId)
        }
    }

    /// Ends the session, once. The one place `end()` is called.
    fileprivate func endSession() {
        guard !over else { return }
        over = true
        inHand = []
        feed.finish()
        let session = self.session
        self.session = nil
        session?.end()
        owner?.ended(self)
    }

    /// Ends the session and closes the socket under it, with no close frame: for a
    /// client that does not read, and for a server that stops.
    fileprivate func drop() {
        endSession()
        channel.close(promise: nil)
    }
}

/// Serves the control channel on `WS /control`, one `ControlSession` per socket,
/// one message per WebSocket text message.
///
/// ## What the library gives
///
/// `WebSocketOutboundWriter.write` hands a frame to the channel and returns. It
/// suspends first while the channel is not writable, which NIO decides by the bytes
/// it holds for the socket: above 64 KiB it is not, and it is again below 32 KiB.
/// A suspended write is resumed by cancelling its task, so a write can be bounded
/// by a task that sleeps. The library sends a close frame when the handler returns,
/// and that write suspends in the same way, so a handler that returns for a client
/// that does not read would be parked there. Such a connection is ended by closing
/// its channel instead, which the route's request context keeps for that.
///
/// ## Reading
///
/// One loop reads the socket. A text that is a message goes to the session's
/// `receive`, any other text to `receiveUnparsed` with the request id
/// `ControlCodec.requestId(inText:)` still finds in it. That includes a text above
/// `ControlProtocol.maxMessageSize`: the library has it whole by then, so its id is
/// read from it, off the main actor. A binary frame is ignored. A frame, or a
/// message in several frames, above `RemoteServer.maxInboundFrame` (8 MiB) makes
/// the library close the socket with 1009.
///
/// The loop hands each frame to the main actor and waits for that hop only, never
/// for `receive` to return. So it reads on while a handler runs, sees the peer
/// close meanwhile, and the session's own bound on waiting requests (64) is what
/// holds a client back.
///
/// ## Writing
///
/// `write` puts the message's text in a queue and returns, on the main actor. One
/// task drains the queue in order. A text above `fragmentSize` (32 KiB) goes out as
/// one message in several frames of that size, so that the write deadline times
/// little at a time.
///
/// The queue's hop back to the main actor carries the number of the message it has
/// written, and `writable()` is called only when that is the number of the last
/// message handed to `write`, once per such moment (the contract `ControlSession`
/// states). "Written" is handed to the channel whole. The channel was writable
/// when the last frame went in, so at most about 96 KiB of it and what came before
/// is still on its way to the socket then, as some of a Unix socket's message is
/// still in the kernel when its `write` returns.
///
/// A connection with more than `maxMessagesWaiting` (1024) messages handed to
/// `write` and not yet written is dropped.
///
/// ## The write deadline
///
/// A frame whose write stays suspended for `writeDeadline` (5 seconds) ends the
/// connection. That is how "no progress" is measured here: the channel stayed
/// unwritable for the whole deadline, so the client took less than what stood above
/// the lower mark, between 32 and 64 KiB, in that time. It is not the zero bytes
/// the Unix socket's `SO_SNDTIMEO` measures: a client that takes less than 6 to
/// 13 KiB a second while more than 64 KiB waits for it is dropped too. Writing in
/// frames of 32 KiB is what keeps the measure that close: a part of 4 MiB written
/// as one frame would have to be taken nearly whole within the deadline. The
/// deadline needs neither the reading loop nor the main actor. Like the Unix
/// socket's, it times only a write that waits: what the channel took whole is not
/// timed, and is looked at again when something more is written.
///
/// ## Ending a connection
///
/// `end()` is called once for every session made, in `endSession()`, from
/// whichever of these comes first.
///
/// - **The peer closes, or the socket fails.** The reading loop ends, the writer is
///   cancelled, and the handler returns.
/// - **The session calls `close`** (another version in the client's `hello`, a
///   first message that is not `hello`, too many requests waiting). The request is
///   queued behind what was handed to `write`, so the `hello` that answers another
///   version goes out first. Then the server sends a close frame and waits for the
///   client's, up to the write deadline. Every step is held to that deadline.
/// - **The write deadline, a write that fails, or the count of waiting messages.**
///   The channel is closed with no close frame: this client is not reading.
/// - **The server stops.** `RemoteServer.stop()` ends every session and closes
///   every channel before it returns.
enum ControlWebSocket {
    /// The largest frame a text is written in.
    static let fragmentSize = 1 << 15

    static func serve(inbound: WebSocketInboundStream, outbound: WebSocketOutboundWriter,
                      channel: any Channel, control: RemoteControlChannel,
                      connections: ControlWebSocketConnections) async {
        let (queue, feed) = AsyncStream<ControlWebSocketConnection.Outgoing>.makeStream()
        guard let connection = await connections.begin(channel: channel, feed: feed, control: control) else {
            return
        }
        let deadline = control.writeDeadline
        let writerEndedFirst = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                guard await write(queue, to: outbound, within: deadline, for: connection) else { return true }
                // Everything the session wrote is out. Now the close, and then the
                // client's answer to it, which ends the reading loop.
                guard await within(deadline, { try await outbound.close(.normalClosure, reason: nil) }) else {
                    return true
                }
                try? await Task.sleep(for: deadline)
                return true
            }
            group.addTask {
                await read(inbound, into: connection)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        // After the reading loop the library ends the socket in its own way. After
        // the writer nothing can be left to it: the client did not take a frame or
        // did not answer the close.
        if writerEndedFirst {
            await connection.drop()
        } else {
            await connection.endSession()
        }
    }

    /// Drains the queue. True when it reached the session's `close`, false when a
    /// write failed or made no progress, or the queue was finished.
    private static func write(_ queue: AsyncStream<ControlWebSocketConnection.Outgoing>,
                              to outbound: WebSocketOutboundWriter, within deadline: Duration,
                              for connection: ControlWebSocketConnection) async -> Bool {
        for await item in queue {
            switch item {
            case .close:
                return true
            case let .text(number, text):
                guard await send(text, to: outbound, within: deadline) else {
                    ControlLog.remote.error("a write made no progress or failed, closing")
                    return false
                }
                Task { @MainActor in connection.wrote(through: number) }
            }
        }
        return false
    }

    /// One message, in as many frames as `fragmentSize` makes of it.
    private static func send(_ text: String, to outbound: WebSocketOutboundWriter,
                             within deadline: Duration) async -> Bool {
        var rest = ByteBuffer(string: text)
        var opcode = WebSocketOpcode.text
        repeat {
            guard let data = rest.readSlice(length: min(fragmentSize, rest.readableBytes)) else { return false }
            let frame = WebSocketFrame(fin: rest.readableBytes == 0, opcode: opcode, data: data)
            guard await within(deadline, { try await outbound.write(.custom(frame)) }) else { return false }
            opcode = .continuation
        } while rest.readableBytes > 0
        return true
    }

    /// Whether `work` returned within `deadline`. When it did not, it is cancelled,
    /// which resumes a write that waits for the channel.
    private static func within(_ deadline: Duration, _ work: @escaping @Sendable () async throws -> Void) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await work()) != nil }
            group.addTask {
                try? await Task.sleep(for: deadline)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private static func read(_ inbound: WebSocketInboundStream,
                             into connection: ControlWebSocketConnection) async {
        do {
            for try await frame in inbound.messages(maxSize: RemoteServer.maxInboundFrame) {
                // The control channel has no binary frame.
                guard case let .text(text) = frame else { continue }
                let parsed: ControlWebSocketConnection.Inbound
                if let message = ControlCodec.message(fromText: text) {
                    parsed = .message(message)
                } else {
                    parsed = .unparsed(requestId: ControlCodec.requestId(inText: text))
                }
                await connection.take(parsed)
            }
        } catch {}
    }
}
