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
/// of `WS /control` and answers 404 to `GET /api/hello`, which is how a client tells
/// a server from before the channel.
package struct RemoteControlChannel: Sendable {
    package var source: ControlStateSource
    package var dispatcher: ControlDispatcher
    /// Where the store's events come from, or nil for a channel that sends none. Its
    /// sessions are never sent `show_terminal`: no client but MCP moves a pane, and
    /// MCP's pane is this Mac's own.
    package var events: ControlEventHub?
    /// How long one write may wait for the client. See `ControlWebSocket`.
    package var writeDeadline: Duration
    /// The bound on a connection's write queue, the one the local server has.
    package var maxMessagesWaiting: Int
    /// The version the route asks for in the query, names in the `hello` that answers
    /// another and reports from `GET /api/hello`. A test passes another number to stand
    /// for a server of a later version. The session itself speaks
    /// `ControlProtocol.version` whatever this says.
    package let version: Int

    package init(source: ControlStateSource, dispatcher: ControlDispatcher,
                 events: ControlEventHub? = nil,
                 writeDeadline: Duration = .seconds(5),
                 maxMessagesWaiting: Int = LocalControlServer.maxMessagesWaiting,
                 version: Int = ControlProtocol.version) {
        self.source = source
        self.dispatcher = dispatcher
        self.events = events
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

    /// How many of the route's handlers have returned, each after its session was
    /// ended. For tests.
    package private(set) var handlersReturned = 0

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
        connection.begin(source: control.source, dispatcher: control.dispatcher, events: control.events)
        return connection
    }

    fileprivate func handlerReturned() {
        handlersReturned += 1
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

    fileprivate func begin(source: ControlStateSource, dispatcher: ControlDispatcher,
                           events: ControlEventHub?) {
        session = ControlSession(dispatcher: dispatcher, source: source,
                                 events: events, showTerminal: false,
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
/// ## What the library gives, and what is not taken from it
///
/// `WebSocketOutboundWriter.write` hands a frame to the channel and returns. It
/// suspends only while the library's writer is marked unwritable, and that mark
/// follows the channel later, on the event loop: a part of a megabyte goes through
/// it frame after frame with no write ever suspending, most of it still in the
/// process. So its return says nothing about the client, and the messages of the
/// channel are not written through it.
///
/// They are written to the connection's channel itself, which the route's request
/// context keeps: `writeAndFlush` with a promise, which NIO fulfils when the kernel
/// has taken the frame's last byte. That is what "written" means on the Unix
/// socket, where `write` returns then.
///
/// The library keeps writing its own frames through its own writer: the pong that
/// answers a ping, its ping every 30 seconds, and the close. Both ways end in the
/// same channel, which writes whole frames in the order they reach its event loop,
/// so a frame is never cut by another. A ping or a pong may land between two
/// frames of one message here, which the WebSocket protocol allows for control
/// frames. So may a close frame of the library, when the client closes or the
/// reading side refuses a message that is too large while the writer is in the
/// middle of a part, and one more frame of that part may then be queued behind
/// the close. A client ignores data after a close, and the connection is ending.
/// The close this type asks for itself, after the session's `close`, goes out
/// through the library after the last promise, so the library's own account of
/// the closing stays right.
///
/// ## Reading
///
/// One loop reads the socket (`SocketMessages`). A text that is a message goes to
/// the session's `receive`, any other text to `receiveUnparsed` with the request
/// id `ControlCodec.requestId(inText:)` still finds in it. That includes a text
/// above `ControlProtocol.maxMessageSize`: the socket has it whole by then, so its
/// id is read from it, off the main actor. A binary message is ignored. A frame, or
/// a message in several frames, above `RemoteServer.maxInboundFrame` (8 MiB) closes
/// the socket with 1009: the library does that for a frame, this type for a message.
///
/// The loop hands each frame to the main actor and waits for that hop only, never
/// for `receive` to return. So it reads on while a handler runs, sees the peer
/// close meanwhile, and the session's own bound on waiting requests (64) is what
/// holds a client back.
///
/// ## Writing
///
/// `write` puts the message's text in a queue and returns, on the main actor. One
/// task drains the queue in order, one frame at a time, the next only after the
/// kernel has taken the one before. A text above `fragmentSize` (32 KiB) goes out
/// as one message in several frames of that size, so the write deadline times
/// little at a time and at most one such frame is in the process for a connection.
///
/// The queue's hop back to the main actor carries the number of the message it has
/// written, and `writable()` is called only when that is the number of the last
/// message handed to `write`, once per such moment (the contract `ControlSession`
/// states). Written is taken by the kernel, whole.
///
/// A connection with more than `maxMessagesWaiting` (1024) messages handed to
/// `write` and not yet written is dropped.
///
/// ## The write deadline
///
/// A frame the kernel has not taken whole within `writeDeadline` (5 seconds) ends
/// the connection: a timer on the channel's event loop closes the channel, which
/// fails the frame's promise. "No progress" is therefore less than one frame, at
/// most 32 KiB, in the deadline. That is not the zero bytes the Unix socket's
/// `SO_SNDTIMEO` measures: a client that takes less than about 6 KiB a second
/// while more waits for it is dropped too. The deadline needs neither the reading
/// loop nor the main actor, and it runs for every frame, so a client that is sent
/// one part and nothing after it is timed like any other. What the kernel has
/// taken is not timed, on either transport.
///
/// ## Ending a connection
///
/// `end()` is called once for every session made, in `endSession()`, from
/// whichever of these comes first.
///
/// - **The peer closes, or the socket fails.** The reading loop ends and the
///   handler returns, after the frame the writer was in, which the deadline bounds.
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
                guard await write(queue, to: channel, within: deadline, for: connection) else { return true }
                // Everything the session wrote is out. Now the close, and then the
                // client's answer to it, which ends the reading loop.
                guard await within(deadline, { try await outbound.close(.normalClosure, reason: nil) }) else {
                    return true
                }
                try? await Task.sleep(for: deadline)
                return true
            }
            group.addTask {
                if await read(inbound, into: connection) {
                    // The library sends this close for a frame that is too large,
                    // and not for a message in several frames that is.
                    _ = await within(deadline, { try await outbound.close(.messageTooLarge, reason: nil) })
                }
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        // After the reading loop the library ends the socket in its own way. After
        // the writer nothing can be left to it: the client did not take a frame or
        // did not answer the close.
        await MainActor.run {
            if writerEndedFirst { connection.drop() } else { connection.endSession() }
            connections.handlerReturned()
        }
    }

    /// Drains the queue. True when it reached the session's `close`, false when a
    /// write failed or made no progress, or the queue was finished.
    private static func write(_ queue: AsyncStream<ControlWebSocketConnection.Outgoing>,
                              to channel: any Channel, within deadline: Duration,
                              for connection: ControlWebSocketConnection) async -> Bool {
        for await item in queue {
            switch item {
            case .close:
                return true
            case let .text(number, text):
                guard await send(text, to: channel, within: deadline) else {
                    ControlLog.remote.error("a write made no progress or failed, closing")
                    return false
                }
                Task { @MainActor in connection.wrote(through: number) }
            }
        }
        return false
    }

    /// One message, in as many frames as `fragmentSize` makes of it, each written
    /// when the kernel has taken the one before. False when a frame failed or was
    /// not taken within `deadline`, and the channel is closed or closing then.
    private static func send(_ text: String, to channel: any Channel, within deadline: Duration) async -> Bool {
        var rest = ByteBuffer(string: text)
        var opcode = WebSocketOpcode.text
        let allowed = TimeAmount.nanoseconds(Int64(deadline / .nanoseconds(1)))
        repeat {
            guard let data = rest.readSlice(length: min(fragmentSize, rest.readableBytes)) else { return false }
            let frame = WebSocketFrame(fin: rest.readableBytes == 0, opcode: opcode, data: data)
            let taken = channel.eventLoop.makePromise(of: Void.self)
            // Closing the channel fails every write it still holds, this one first.
            let timer = channel.eventLoop.scheduleTask(in: allowed) { channel.close(promise: nil) }
            channel.writeAndFlush(frame, promise: taken)
            let written = (try? await taken.futureResult.get()) != nil
            timer.cancel()
            guard written else { return false }
            opcode = .continuation
        } while rest.readableBytes > 0
        return true
    }

    /// Whether `work` returned within `deadline`. When it did not, it is cancelled,
    /// which resumes a write of the library that waits for the channel.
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

    /// Reads until the socket ends. True when it ended on a frame or a message
    /// above the limit, which is still to be answered with a close.
    private static func read(_ inbound: WebSocketInboundStream,
                             into connection: ControlWebSocketConnection) async -> Bool {
        var messages = SocketMessages(inbound, maxFrame: RemoteServer.maxInboundFrame,
                                      maxMessage: RemoteServer.maxInboundFrame)
        while true {
            switch await messages.next() {
            case .message(.binary):
                // The control channel has no binary message.
                continue
            case let .message(.text(text)):
                let parsed: ControlWebSocketConnection.Inbound
                if let message = ControlCodec.message(fromText: text) {
                    parsed = .message(message)
                } else {
                    parsed = .unparsed(requestId: ControlCodec.requestId(inText: text))
                }
                await connection.take(parsed)
            case .messageTooLarge, .frameTooLarge:
                // A frame that is too large is refused by the socket's decoder
                // before it gets here, as long as the two limits are one number.
                return true
            case .end:
                return false
            }
        }
    }
}
