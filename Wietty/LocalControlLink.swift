import Darwin
import Foundation
import WiettyShared

/// The control channel over the Unix socket of this Mac's own core
/// (`LocalControlServer`), one message per socket frame: four bytes of big endian
/// length, the type byte `0x01`, the JSON.
///
/// The link of this Mac's own section: its `WorkspaceStore` is made on it
/// (`WorkspaceStore.local`).
///
/// **Threads.** Nothing here runs on the caller's thread but the bookkeeping.
/// `start()` puts the connect on the link's serial queue, and every `send` goes
/// through that queue behind it, so a message sent right after `start()` waits for
/// the socket and is not dropped, as `WebSocketControlLink` has it. Reading has a
/// thread of its own, started once the socket is connected, and it reads whether or
/// not anybody takes the events: the server ends a client that leaves its answers
/// unread for five seconds.
///
/// **Receiving.** A frame of type `0x01` whose JSON is a message is a `.message`,
/// one whose JSON is no message is `.unparsed` with its text. A frame of another
/// type, or with no type byte, is skipped with no event. A frame whose JSON would
/// be above `ControlProtocol.maxMessageSize` closes the link: the server sends
/// none, so it is a lost frame boundary.
///
/// **Sending.** A message above `ControlProtocol.maxMessageSize` is not sent, and
/// the link stays open. A write that fails closes the link.
///
/// **Closing.** The link closes when the socket cannot be connected (a path that
/// does not exist and a socket nobody listens on are the two a stopped server
/// leaves, `ENOENT` and `ECONNREFUSED`), when the server closes, when a read or a
/// write fails, on `stop()`, and when the link is released. Whichever comes first
/// makes the one `.closed`. The socket is never half closed: the server takes a
/// client that shuts down its writing side for gone.
///
/// **The descriptor** is shut down by whoever ends the link and closed by one
/// place only, after the queue has finished the write it was in, so no `read` or
/// `write` ever meets a number that was closed or given out again.
final class LocalControlLink: ControlLink, Sendable {
    let events: AsyncStream<ControlLinkEvent>
    private let connection: Connection

    /// `path` is the server's socket, the settings directory's `control.sock` (or its
    /// fallback) in the app (`ServerRuntime.endpoints`).
    /// Nothing is opened before `start()`.
    init(path: String) {
        let (events, continuation) = AsyncStream.makeStream(of: ControlLinkEvent.self, bufferingPolicy: .unbounded)
        self.events = events
        connection = Connection(path: path, continuation: continuation)
    }

    deinit {
        connection.stop()
    }

    func start() {
        connection.start()
    }

    func send(_ message: ControlMessage) {
        connection.send(message)
    }

    func stop() {
        connection.stop()
    }

    /// A connected socket, or nil. Every failure is the same to the link's
    /// owner: no connection, try again later. Also the window's probe of whether a
    /// server listens (`ServerRuntime.connects`), which closes it at once.
    static func connectedSocket(at path: String) -> Int32? {
        try? connect(at: path).get()
    }

    /// The connected descriptor, or the error of what failed: `ENOENT` for a path with
    /// no file (and for one too long for a socket address, which no server can have
    /// bound), `ECONNREFUSED` for a socket file nobody listens on.
    static func connect(at path: String) -> Result<Int32, POSIXError> {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        // With room for the terminating zero.
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            return .failure(POSIXError(.ENOENT))
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        // A child this process spawns must not inherit the socket. Not atomic
        // with `socket()`: Darwin has no `SOCK_CLOEXEC`.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // A server that goes away mid write must not raise SIGPIPE.
        var suppress: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppress, socklen_t(MemoryLayout<Int32>.size))
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            return .failure(POSIXError(code))
        }
        return .success(fd)
    }

    /// The socket and what runs on it. Apart from the link, so that the reading
    /// thread and the queue hold this and not the link: a link nobody holds any
    /// more is released, and its `deinit` ends the connection.
    private final class Connection: @unchecked Sendable {
        private enum Phase {
            case idle
            /// `start()` was called and the connect is queued or under way.
            case connecting
            case open(Int32)
            /// The socket was shut down and the reading thread is about to close it.
            case ending(Int32)
            case closed
        }

        private let path: String
        private let continuation: AsyncStream<ControlLinkEvent>.Continuation
        private let queue = DispatchQueue(label: "eu.kloosterman.wietty.local-control-link")
        private let lock = NSLock()
        /// Guarded by `lock`. Events are yielded with the lock held too, so none
        /// follows `.closed`.
        private var phase = Phase.idle

        init(path: String, continuation: AsyncStream<ControlLinkEvent>.Continuation) {
            self.path = path
            self.continuation = continuation
        }

        func start() {
            let begins: Bool = lock.withLock {
                guard case .idle = phase else { return false }
                phase = .connecting
                return true
            }
            guard begins else { return }
            queue.async { [self] in connect() }
        }

        func send(_ message: ControlMessage) {
            // Above the limit the server would not read it. Not sent, and the link stays.
            guard isStarted, let frame = try? ControlCodec.socketFrame(for: message) else { return }
            queue.async { [self] in
                guard let fd = openDescriptor else { return }
                if !Self.writeAll(frame, to: fd) { shutDown() }
            }
        }

        func stop() {
            let closesNow: Bool = lock.withLock {
                switch phase {
                case .idle, .connecting:
                    // No socket yet, and no thread to close one: the connect finds
                    // the link closed and makes none.
                    phase = .closed
                    return true
                case .open, .ending, .closed:
                    return false
                }
            }
            if closesNow { finishEvents() } else { shutDown() }
        }

        private var isStarted: Bool {
            lock.withLock {
                switch phase {
                case .connecting, .open: true
                case .idle, .ending, .closed: false
                }
            }
        }

        private var openDescriptor: Int32? {
            lock.withLock {
                if case .open(let fd) = phase { return fd }
                return nil
            }
        }

        /// The one `.closed`, and the end of the stream. Called by whoever moved
        /// `phase` to `.closed`.
        private func finishEvents() {
            lock.withLock {
                continuation.yield(.closed)
                continuation.finish()
            }
        }

        /// Makes the reading thread see the end. It closes nothing.
        private func shutDown() {
            lock.withLock {
                guard case .open(let fd) = phase else { return }
                phase = .ending(fd)
                // Both directions at once, and only when the link is over.
                shutdown(fd, SHUT_RDWR)
            }
        }

        // MARK: The queue

        private func connect() {
            let fd = LocalControlLink.connectedSocket(at: path)
            let opened: Bool = lock.withLock {
                guard case .connecting = phase else { return false }
                guard let fd else {
                    phase = .closed
                    continuation.yield(.closed)
                    continuation.finish()
                    return false
                }
                phase = .open(fd)
                return true
            }
            guard opened, let fd else {
                // Stopped meanwhile, or not connected.
                if let fd { close(fd) }
                return
            }
            let thread = Thread { [self] in
                readFrames(from: fd)
                shutDown()
                // The write the queue was in has returned, and no later one finds
                // the descriptor.
                queue.sync {}
                lock.withLock {
                    phase = .closed
                    close(fd)
                    continuation.yield(.closed)
                    continuation.finish()
                }
            }
            thread.name = "eu.kloosterman.wietty.local-control-link"
            thread.start()
        }

        private static func writeAll(_ bytes: [UInt8], to fd: Int32) -> Bool {
            var offset = 0
            return bytes.withUnsafeBytes { raw in
                while offset < raw.count {
                    let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if written > 0 { offset += written; continue }
                    if written < 0, errno == EINTR { continue }
                    return false
                }
                return true
            }
        }

        // MARK: The reading thread

        private func readFrames(from fd: Int32) {
            while true {
                guard let header = Self.read(4, from: fd) else { return }
                let length = header.reduce(0) { $0 << 8 | Int($1) }
                // No type byte: nothing to skip.
                guard length > 0 else { continue }
                guard length - 1 <= ControlProtocol.maxMessageSize else { return }
                guard let frame = Self.read(length, from: fd) else { return }
                guard frame[0] == 0x01 else { continue }
                let payload = Array(frame.dropFirst())
                let event: ControlLinkEvent
                if let message = ControlCodec.message(fromSocketPayload: payload) {
                    event = .message(message)
                } else if let text = String(bytes: payload, encoding: .utf8) {
                    event = .unparsed(text)
                } else {
                    continue
                }
                let delivered: Bool = lock.withLock {
                    guard case .open = phase else { return false }
                    continuation.yield(event)
                    return true
                }
                guard delivered else { return }
            }
        }

        /// Exactly `count` bytes, or nil when the connection ends first.
        private static func read(_ count: Int, from fd: Int32) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count)
            var filled = 0
            while filled < count {
                let got = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + filled, count - filled) }
                if got < 0, errno == EINTR { continue }
                guard got > 0 else { return nil }
                filled += got
            }
            return bytes
        }
    }
}

/// How the local section's store is set up, apart from the link it is made on.
enum LocalWorkspaces {
    /// How long the store waits before it asks for another link after one closed.
    ///
    /// Never zero. A link closes at once when nothing listens (`ENOENT` and
    /// `ECONNREFUSED`, which a stopped server leaves), and the server closes a link
    /// it refuses at its connection cap without a word, so a retry with no delay
    /// would spin.
    static let retryDelay: Duration = .seconds(1)
}

extension WorkspaceStore {
    /// The store of this Mac's own section: the control channel of this Mac's server
    /// (`wietty-server`), over its Unix socket.
    ///
    /// It has no probe. There is no HTTP beside a Unix socket to ask why a link
    /// closed, and nothing to learn: no token to be wrong, and no older server to be
    /// talking to. So a link that closes makes the store `.unreachable` at once, and
    /// it asks for another after `retryDelay`, for as long as it takes.
    ///
    /// - Parameter path: where the server listens, asked for every link. Nil (no
    ///   path fits a socket address) leaves the store `.unreachable` for good.
    ///   The settings directory's `control.sock` (or its fallback) in the app.
    /// - Parameter requestTimeout: how long a request may go unanswered, and a link
    ///   without its first state. Nil in the app, which leaves it to the package's
    ///   own default. A test passes one.
    /// - Parameter retryDelay: see `LocalWorkspaces.retryDelay`. A test passes its
    ///   own, short to see a reconnect and long to see that none is made before it.
    static func local(path: @escaping @MainActor () -> String?,
                      requestTimeout: Duration? = nil,
                      retryDelay: Duration = LocalWorkspaces.retryDelay) -> WorkspaceStore {
        let makeLink: @MainActor () -> (any ControlLink)? = { path().map { LocalControlLink(path: $0) } }
        guard let requestTimeout else {
            return WorkspaceStore(makeLink: makeLink, retryDelay: retryDelay)
        }
        return WorkspaceStore(makeLink: makeLink, requestTimeout: requestTimeout, retryDelay: retryDelay)
    }
}
