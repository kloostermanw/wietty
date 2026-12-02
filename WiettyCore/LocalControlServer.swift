import Foundation
import Darwin
import os
import WiettyShared

package extension ControlLog {
    static let local = Logger(subsystem: "eu.kloosterman.wietty", category: "control")
}

/// Serves the control channel on a Unix socket, to clients on this Mac.
///
/// One `ControlSession` per connection, over the codec's socket framing: four bytes
/// of big endian length (the type byte plus the JSON), the type byte `0x01`, the
/// JSON. Admission is the socket's permissions, as the stream's local socket has
/// them (`PrivateSocket`), and a peer that is not this user is closed before a byte
/// is read. There is no token. It runs whatever the remote access setting says.
///
/// ## Starting and stopping
///
/// `start()` binds the socket and accepts, `stop()` ends every connection and
/// unlinks the socket, and a `start()` after a `stop()` binds again. Both are called
/// on the main actor. `stop()` ends every session before it returns, so nothing is
/// written for this server after it. It waits for no thread: each connection is
/// shut down and its own reading thread closes it a moment later.
///
/// ## Threads
///
/// Each connection has a thread that reads it and a serial queue that writes it.
/// The session lives on the main actor.
///
/// **Reading does not wait for the session.** The reading thread parses each frame
/// and hands it to the main actor, which calls `receive` and does not wait for it to
/// return. The session queues requests behind a handler that is still running (up
/// to 64, and closes the connection beyond), so the reading thread is never parked
/// in a handler and sees the peer close while one runs. The kernel's buffer
/// therefore holds no client back, and two counts do instead. While a handler is
/// suspended it is the session's queue. When handlers answer at once, nothing
/// waits there, and what a client that sends without reading piles up is answers:
/// that is bounded by `maxMessagesWaiting` (see "Writing" below).
///
/// **What a client may do.** At most 64 requests may wait behind a handler that
/// suspends, and a client that pipelines more is disconnected with no answer to
/// any of them. Requests whose handlers return at once can be pipelined by the
/// hundred, as long as the client reads the answers.
///
/// Frames on their way to the main actor are bounded too (`maxFramesInHand`, and
/// `ControlProtocol.maxMessageSize` bytes unless nothing else is in hand): the
/// reading thread waits beyond that, for the main actor's next turn and never for a
/// handler. Frames reach the session in the order they were read, because each hop
/// takes the oldest frame in hand rather than one of its own.
///
/// **Writing never blocks the main actor.** `write` frames the message and puts it
/// on the connection's queue. The queue's hop back to the main actor carries the
/// number of the message it has written, and `writable()` is called only when that
/// is the number of the last message handed to `write`: every message so far has
/// left the queue, and once per such moment (the contract `ControlSession` states).
/// The same two numbers bound the queue: a connection with more than
/// `maxMessagesWaiting` (1024) messages handed to `write` and not yet written is
/// ended, which is what becomes of a client that sends fast requests and reads no
/// answer before the write deadline has anything to time.
///
/// ## Frames
///
/// - A frame of type `0x01` whose JSON is a message goes to `receive`.
/// - Any other frame goes to `receiveUnparsed`: JSON that is no message, with the
///   request id when it still shows one, and with no id a type byte other than
///   `0x01` (its bytes are skipped unread), a length of zero (no type byte) or one
///   (no JSON). Before `hello` the session
///   closes on any of them, after it they are answered `invalid` or ignored.
/// - A frame whose JSON would be above `ControlProtocol.maxMessageSize` is read and
///   discarded 64 KiB at a time and handed on as unparsed with no id, since reading
///   its id would mean holding it. The connection stays.
/// - A frame above `maxSkippedFrame` (64 MiB) ends the connection instead. This is
///   a deliberate deviation from the spec, which has every message that is too
///   large and shows no id "dropped": no client of this protocol writes one, so the
///   likelier cause is a lost frame boundary, and skipping up to 4 GiB of what
///   follows would swallow good frames in silence.
///
/// ## The write deadline
///
/// A write that makes no progress for `writeDeadline` (5 seconds) ends the
/// connection. It is the socket's `SO_SNDTIMEO`, as `LocalStreamServer` measures it:
/// what restarts it is the client reading, so a client that reads slowly but
/// steadily keeps its connection. It runs on the connection's queue and needs
/// neither the reading thread nor the main actor.
///
/// ## Ending a connection
///
/// Whatever notices the end (the peer closing, a read error, the write deadline,
/// the session's `close`, `stop()`) only shuts the socket down, under the
/// connection's lock. That makes the reading thread's `read` return, and the
/// reading thread then ends the connection, once, in this order: `shutdown` (a
/// write blocked on the socket fails at once, and no write starts after it), a wait
/// for the write queue (the write in progress has returned), `close`. So the
/// descriptor is never closed while a `read` or a `write` could still use it, and
/// nothing else ever touches a descriptor number that may have been reused. Then
/// the main actor is told, and calls the session's `end()` unless `stop()` already
/// has: once for every session made.
///
/// **After the session calls `close`** (another version, a first message that is
/// not `hello`, too many requests waiting), the shutdown is put on the write queue
/// behind what was already handed to `write`, so the `hello` that answers another
/// version arrives before the connection ends. Each of those writes is held to the
/// deadline, and the first that fails skips the rest.
///
/// A peer that shuts down only its writing side is treated as gone: a client waits
/// for its answers with the connection whole.
@MainActor
package final class LocalControlServer {
    /// The most connections served at once by default. One more is closed at its
    /// accept, with nothing sent, so its client sees a lost connection and tries again.
    package nonisolated static let maxConnections = 256
    /// How many frames may be on their way from a reading thread to the main actor.
    nonisolated static let maxFramesInHand = 16
    /// The most messages a connection may have handed to `write` and not yet
    /// written. One more ends it. The WebSocket transport uses the same number.
    package nonisolated static let maxMessagesWaiting = 1024
    /// The largest frame that is skipped. A larger one ends the connection.
    package nonisolated static let maxSkippedFrame = 64 << 20
    /// The type byte of a frame that carries JSON, as the stream's socket has it.
    package nonisolated static let jsonType: UInt8 = 0x01

    package let path: String

    private let source: ControlStateSource
    private let dispatcher: ControlDispatcher
    private let events: ControlEventHub?
    private let writeDeadline: TimeInterval
    private let connectionLimit: Int
    private let waitingLimit: Int
    private let tally = ControlConnectionTally()
    private var run: ControlListener?

    /// - Parameter path: absolute. A stale file there is replaced at `start()`.
    /// - Parameter writeDeadline: the write deadline above. A test passes a short one.
    /// - Parameter maxConnections: the cap, `LocalControlServer.maxConnections`
    ///   unless a test lowers it.
    /// - Parameter maxMessagesWaiting: the bound on a connection's write queue,
    ///   `LocalControlServer.maxMessagesWaiting` unless a test lowers it.
    /// - Parameter events: where the store's events come from. Its sessions are made
    ///   to be sent `show_terminal` too, which is this socket's alone: its client is
    ///   this Mac's own window, the one pane MCP may move. Nil sends no event.
    package init(path: String, source: ControlStateSource, dispatcher: ControlDispatcher,
                 events: ControlEventHub? = nil, writeDeadline: TimeInterval = 5,
                 maxConnections: Int = LocalControlServer.maxConnections,
                 maxMessagesWaiting: Int = LocalControlServer.maxMessagesWaiting) {
        self.path = path
        self.source = source
        self.dispatcher = dispatcher
        self.events = events
        self.writeDeadline = writeDeadline
        self.connectionLimit = maxConnections
        self.waitingLimit = maxMessagesWaiting
    }

    package var isRunning: Bool { run != nil }

    /// How many sessions were made and how many were ended, over every run. For
    /// tests and logs.
    package var sessionsMade: Int { tally.made }
    package var sessionsEnded: Int { tally.ended }

    /// The connections of this run that are not yet closed. For tests and logs.
    package var connectionCount: Int { run?.connectionCount ?? 0 }

    /// Binds the socket and starts accepting. Does nothing while running.
    package func start() throws {
        guard run == nil else { return }
        run = try ControlListener(path: path, source: source, dispatcher: dispatcher, events: events,
                                  tally: tally, writeDeadline: writeDeadline,
                                  connectionLimit: connectionLimit, waitingLimit: waitingLimit)
    }

    /// Stops accepting, ends every session and connection, and unlinks the socket.
    /// Does nothing when not running.
    package func stop() {
        guard let run else { return }
        self.run = nil
        for connection in run.halt() { connection.endSession() }
    }
}

/// The sessions a server made and ended.
@MainActor
private final class ControlConnectionTally {
    var made = 0
    var ended = 0
}

/// One run of the server, from its bind to its `halt`: the listening socket and the
/// connections accepted from it. A run of its own, and never reused, so an accept
/// still under way when the server stops cannot join the next run.
private final class ControlListener: @unchecked Sendable {
    /// How long accepting pauses when the process is out of descriptors or memory.
    private static let acceptRetryDelay: DispatchTimeInterval = .milliseconds(100)

    private let path: String
    private let source: ControlStateSource
    private let dispatcher: ControlDispatcher
    private let events: ControlEventHub?
    private let tally: ControlConnectionTally
    private let writeDeadline: TimeInterval
    private let connectionLimit: Int
    private let waitingLimit: Int
    private let queue = DispatchQueue(label: "eu.kloosterman.wietty.local-control")
    private let boundFile: PrivateSocket.Identity
    /// Closes the listening descriptor in its cancel handler, and nothing else does.
    private let listenSource: DispatchSourceRead

    private let lock = NSLock()
    private var connections: [ObjectIdentifier: ControlConnection] = [:]
    private var halted = false

    init(path: String, source: ControlStateSource, dispatcher: ControlDispatcher,
         events: ControlEventHub?, tally: ControlConnectionTally, writeDeadline: TimeInterval, connectionLimit: Int,
         waitingLimit: Int) throws {
        self.path = path
        self.source = source
        self.dispatcher = dispatcher
        self.events = events
        self.tally = tally
        self.writeDeadline = writeDeadline
        self.connectionLimit = connectionLimit
        self.waitingLimit = waitingLimit
        let (fd, identity) = try PrivateSocket.listen(at: path, backlog: 64)
        boundFile = identity
        listenSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        listenSource.setEventHandler { [weak self] in self?.acceptAll(fd) }
        listenSource.setCancelHandler { close(fd) }
        listenSource.resume()
    }

    deinit { _ = halt() }

    var connectionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return connections.count
    }

    /// The source's event handler: the listener cannot be closed while this runs,
    /// because only the source's cancel handler closes it.
    private func acceptAll(_ listener: Int32) {
        while true {
            let fd = Darwin.accept(listener, nil, nil)
            if fd < 0 {
                let code = errno
                if code == EINTR || code == ECONNABORTED { continue }
                if code == EMFILE || code == ENFILE || code == ENOMEM || code == ENOBUFS {
                    pauseAccepting()
                }
                return
            }
            prepare(fd)
            // Before a byte is read, and before any thread exists for it.
            guard LocalStreamServer.isSameUser(fd) else {
                close(fd)
                continue
            }
            let connection = ControlConnection(fd: fd, writeDeadline: writeDeadline,
                                               waitingLimit: waitingLimit)
            lock.lock()
            let admitted = !halted && connections.count < connectionLimit
            if admitted { connections[ObjectIdentifier(connection)] = connection }
            lock.unlock()
            guard admitted else {
                close(fd)
                continue
            }
            // The session is made on the main actor, and the reading thread starts
            // there, after it.
            Task { @MainActor [source, dispatcher, events, tally] in
                connection.begin(source: source, dispatcher: dispatcher, events: events, tally: tally) { [weak self] in
                    self?.forget(connection)
                }
            }
        }
    }

    /// Stops accepting for `acceptRetryDelay`: out of descriptors the listener stays
    /// readable, and the source would fire again at once (see `LocalStreamServer`).
    private func pauseAccepting() {
        // On the source's own queue, inside its handler. The resume holds the
        // source, which must not be released while suspended.
        listenSource.suspend()
        queue.asyncAfter(deadline: .now() + Self.acceptRetryDelay) { [listenSource] in listenSource.resume() }
    }

    /// What an accepted socket does not inherit from the listener, or must not.
    private func prepare(_ fd: Int32) {
        // `accept` does not carry FD_CLOEXEC over.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Darwin does carry O_NONBLOCK over, and every read and write here blocks.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        // A client that goes away mid write must not raise SIGPIPE.
        var suppressSigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppressSigpipe, socklen_t(MemoryLayout<Int32>.size))
    }

    private func forget(_ connection: ControlConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = nil
        lock.unlock()
    }

    /// Stops accepting, shuts every connection down and removes the socket file.
    /// Returns the connections there were, so the server can end their sessions.
    /// Idempotent, from any thread, and waits for nothing.
    func halt() -> [ControlConnection] {
        lock.lock()
        guard !halted else { lock.unlock(); return [] }
        halted = true
        let all = Array(connections.values)
        lock.unlock()

        for connection in all { connection.finish() }
        listenSource.cancel()
        PrivateSocket.unlink(path, ifStill: boundFile)
        return all
    }
}

/// One client of the server, from its accept to its close.
private final class ControlConnection: @unchecked Sendable {
    /// What a frame is to the session.
    enum Inbound: Sendable {
        case message(ControlMessage)
        case unparsed(requestId: Int?)
    }

    private let fd: Int32
    private let writeDeadline: TimeInterval
    private let waitingLimit: Int
    private let writeQueue = DispatchQueue(label: "eu.kloosterman.wietty.local-control.write")

    /// Guards the four below it, and wakes a reading thread that waits for room.
    private let state = NSCondition()
    /// Whether `fd` is still this connection's. Cleared only by the reading thread's
    /// close, under the lock, so a shutdown from elsewhere never reaches a reused number.
    private var open = true
    /// The socket was shut down: nothing more is read or written, and the reading
    /// thread ends the connection.
    private var finished = false
    /// Frames read and not yet taken up by the main actor, oldest first.
    private var inHand: [(frame: Inbound, bytes: Int)] = []
    private var bytesInHand = 0

    /// Whether the socket has its send timeout. Read and written on the write queue only.
    private var hasSendTimeout = false

    @MainActor private var session: ControlSession?
    @MainActor private var tally: ControlConnectionTally?
    /// The session was ended, or is never to be made.
    @MainActor private var over = false
    /// How many messages were handed to `write`.
    @MainActor private var handed = 0
    /// The number of the last message the write queue said it has written.
    @MainActor private var writtenThrough = 0

    init(fd: Int32, writeDeadline: TimeInterval, waitingLimit: Int) {
        self.fd = fd
        self.writeDeadline = writeDeadline
        self.waitingLimit = waitingLimit
    }

    // MARK: The main actor's side

    /// Makes the session and starts the reading thread. `onClosed` runs on the main
    /// actor after the descriptor is closed and the session ended.
    @MainActor
    func begin(source: ControlStateSource, dispatcher: ControlDispatcher, events: ControlEventHub?,
               tally: ControlConnectionTally,
               onClosed: @escaping @MainActor @Sendable () -> Void) {
        // `stop()` may have come first. The thread starts all the same: it is what
        // closes the descriptor.
        if !over {
            self.tally = tally
            tally.made += 1
            session = ControlSession(dispatcher: dispatcher, source: source,
                                     events: events, showTerminal: true,
                                     write: { [self] in write($0) },
                                     close: { [self] in closeAfterFlush() })
        }
        let thread = Thread { [self] in
            readFrames()
            // The one order that never closes a descriptor a write still uses.
            finish()
            writeQueue.sync {}
            closeDescriptor()
            Task { @MainActor in
                endSession()
                onClosed()
            }
        }
        thread.name = "eu.kloosterman.wietty.local-control.connection"
        thread.start()
    }

    /// Ends the session, once. The one place `end()` is called.
    @MainActor
    func endSession() {
        over = true
        guard let session else { return }
        self.session = nil
        tally?.ended += 1
        session.end()
    }

    /// The session's `write`.
    @MainActor
    private func write(_ message: ControlMessage) {
        let frame: [UInt8]
        do {
            frame = try ControlCodec.socketFrame(for: message)
        } catch {
            // The source offers no part this large and a response is small, so this
            // is a fault. The client would wait for the message for good.
            ControlLog.local.fault("a message too large to frame ended its connection")
            finish()
            return
        }
        guard handed - writtenThrough < waitingLimit else {
            // A client that asks and does not read. Ended as a write that failed is.
            ControlLog.local.error("""
                more than \(self.waitingLimit, privacy: .public) messages were waiting to be written, closing
                """)
            finish()
            return
        }
        handed += 1
        let number = handed
        writeQueue.async { [self] in
            guard put(frame) else { return }
            Task { @MainActor in wrote(through: number) }
        }
    }

    /// The write queue has written every message up to `number`.
    @MainActor
    private func wrote(through number: Int) {
        writtenThrough = max(writtenThrough, number)
        // A later message is still queued: its own hop tells.
        guard number == handed else { return }
        session?.writable()
    }

    /// The session's `close`: what was handed to `write` goes out first.
    @MainActor
    private func closeAfterFlush() {
        writeQueue.async { [self] in finish() }
    }

    /// Takes the oldest frame in hand to the session, without waiting for a request
    /// to be answered.
    @MainActor
    private func deliverNext() async {
        guard let frame = takeFrame(), let session else { return }
        switch frame {
        case .message(let message): await session.receive(message)
        case .unparsed(let requestId): session.receiveUnparsed(requestId: requestId)
        }
    }

    // MARK: Any thread

    /// Shuts the socket down, which makes a blocked write fail and the reading
    /// thread see the end. Safe from any thread, and never closes anything.
    func finish() {
        state.lock()
        finished = true
        if open { shutdown(fd, SHUT_RDWR) }
        state.broadcast()
        state.unlock()
    }

    private var isFinished: Bool {
        state.lock(); defer { state.unlock() }
        return finished
    }

    private func takeFrame() -> Inbound? {
        state.lock(); defer { state.unlock() }
        guard !inHand.isEmpty else { return nil }
        let taken = inHand.removeFirst()
        bytesInHand -= taken.bytes
        state.broadcast()
        return taken.frame
    }

    // MARK: The reading thread

    private func closeDescriptor() {
        state.lock()
        if open {
            open = false
            close(fd)
        }
        state.unlock()
    }

    /// Reads frames until the connection ends.
    private func readFrames() {
        var scratch = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            guard let header = read(4, using: &scratch) else { return }
            let length = header.reduce(0) { $0 << 8 | Int($1) }
            // No type byte at all.
            guard length > 0 else {
                guard hand(.unparsed(requestId: nil), bytes: 0) else { return }
                continue
            }
            guard length - 1 <= ControlProtocol.maxMessageSize else {
                guard length <= LocalControlServer.maxSkippedFrame else {
                    ControlLog.local.error("""
                        a frame of \(length, privacy: .public) bytes is more than is skipped, closing
                        """)
                    return
                }
                ControlLog.local.error("a frame of \(length, privacy: .public) bytes was skipped")
                guard skip(length, using: &scratch),
                      hand(.unparsed(requestId: nil), bytes: 0) else { return }
                continue
            }
            guard let type = read(1, using: &scratch)?.first else { return }
            // Nothing of it is looked at, so nothing of it is held.
            guard type == LocalControlServer.jsonType else {
                guard skip(length - 1, using: &scratch),
                      hand(.unparsed(requestId: nil), bytes: 0) else { return }
                continue
            }
            guard let payload = read(length - 1, using: &scratch) else { return }
            guard hand(Self.inbound(payload), bytes: payload.count) else { return }
        }
    }

    /// What the JSON of a frame is to the session.
    static func inbound(_ payload: [UInt8]) -> Inbound {
        if let message = ControlCodec.message(fromSocketPayload: payload) { return .message(message) }
        let text = String(bytes: payload, encoding: .utf8)
        return .unparsed(requestId: text.flatMap(ControlCodec.requestId(inText:)))
    }

    /// Exactly `count` bytes, or nil when the connection ends first. Grows as the
    /// bytes arrive, so a length alone reserves nothing.
    private func read(_ count: Int, using scratch: inout [UInt8]) -> [UInt8]? {
        var bytes: [UInt8] = []
        while bytes.count < count {
            let got = readSome(min(scratch.count, count - bytes.count), into: &scratch)
            guard got > 0 else { return nil }
            bytes.append(contentsOf: scratch[0..<got])
        }
        return bytes
    }

    /// Reads and discards `count` bytes. False when the connection ends first.
    private func skip(_ count: Int, using scratch: inout [UInt8]) -> Bool {
        var left = count
        while left > 0 {
            let got = readSome(min(scratch.count, left), into: &scratch)
            guard got > 0 else { return false }
            left -= got
        }
        return true
    }

    /// One `read` of at most `count` bytes. Zero or less at the end of the connection.
    private func readSome(_ count: Int, into scratch: inout [UInt8]) -> Int {
        while true {
            let got = scratch.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, count) }
            if got < 0, errno == EINTR { continue }
            return got
        }
    }

    /// Hands a frame to the main actor, after waiting for room. False once the
    /// connection is finished.
    private func hand(_ frame: Inbound, bytes: Int) -> Bool {
        state.lock()
        while !finished, !inHand.isEmpty,
              inHand.count >= LocalControlServer.maxFramesInHand
                || bytesInHand + bytes > ControlProtocol.maxMessageSize {
            state.wait()
        }
        guard !finished else {
            state.unlock()
            return false
        }
        inHand.append((frame, bytes))
        bytesInHand += bytes
        state.unlock()
        // The hop takes the oldest frame in hand, so the order the hops run in
        // does not matter.
        Task { @MainActor in await deliverNext() }
        return true
    }

    // MARK: The write queue

    /// One frame, written in full, or the connection is finished. False then, and
    /// when it was finished already. The descriptor is open for the call: it is
    /// closed only after the reading thread has waited for this queue, with
    /// `finished` set before that.
    private func put(_ frame: [UInt8]) -> Bool {
        guard !isFinished else { return false }
        guard writeAll(frame) else {
            ControlLog.local.error("a write made no progress or failed, closing")
            finish()
            return false
        }
        return true
    }

    /// Writes every byte, or gives up once the socket has accepted nothing for the
    /// write deadline. The deadline is the socket's `SO_SNDTIMEO`, which bounds each
    /// wait for room inside one `write`: a call that copied nothing in that time
    /// fails with `EAGAIN`, and one that copied part of the frame and then waited
    /// that long returns short. A short return that came sooner was a signal, and
    /// the write goes on. As `LocalStreamServer` does it, whose comment says why
    /// nothing simpler works on macOS; copied here so that file is not touched.
    private func writeAll(_ bytes: [UInt8]) -> Bool {
        let deadline = max(writeDeadline, 0.001)
        if !hasSendTimeout { hasSendTimeout = LocalStreamServer.setSendTimeout(fd, deadline) == 0 }
        // Without the timeout a client that stopped would hold this queue for good.
        guard hasSendTimeout else { return false }
        let allowed = UInt64(deadline * 1e9)
        var offset = 0
        return bytes.withUnsafeBytes { raw in
            while offset < raw.count {
                let started = DispatchTime.now().uptimeNanoseconds
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    // EAGAIN: no byte accepted for the whole deadline.
                    return false
                }
                guard written > 0 else { return false }
                offset += written
                if offset < raw.count, DispatchTime.now().uptimeNanoseconds - started >= allowed { return false }
            }
            return true
        }
    }
}
