import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdWebSocket
import Logging
import NIOCore
import os
import WiettyShared

/// Logging for the LAN server.
///
/// A viewer is told the status and, for a failure, the reason; neither reaches the
/// person sitting at the Mac that actually refused. This is that Mac's own copy,
/// and `os.Logger` explicitly because Hummingbird's `Logging` module spells its own
/// type the same way.
package enum RemoteLog {
    package static let server = os.Logger(subsystem: "eu.kloosterman.wietty", category: "remote")
}

/// The request context of the WebSocket routes: the library's basic one, and the
/// connection's channel beside it. The control channel closes that channel to end
/// a client that does not read, for whom the library's close frame would wait as
/// every other write does (see `ControlWebSocket`).
struct RemoteSocketContext: RequestContext, WebSocketRequestContext {
    var coreContext: CoreRequestContextStorage
    let webSocket: WebSocketHandlerReference<Self>
    let channel: any Channel

    init(source: Source) {
        coreContext = .init(source: source)
        webSocket = .init()
        channel = source.channel
    }
}

/// LAN-facing HTTP + WebSocket server. Serves the web client, a token-gated
/// session list, a token-gated per-session terminal socket bridged to a
/// `ScreenStreaming` implementation, and the control channel on `WS /control`
/// (`ControlWebSocket`). Opt-in and best-effort: startup failures are recorded,
/// never fatal.
@MainActor
package final class RemoteServer {
    package static let defaultPort = 7434

    private let store: ProjectStore
    private let streamer: any ScreenStreaming
    private let token: RemoteAccessToken
    private let host: String
    private let port: Int
    private let closeGrace: Duration
    private let control: RemoteControlChannel?
    /// The control channel's connections of this server. For tests and logs, and
    /// for `stop()`.
    package let controlConnections = ControlWebSocketConnections()
    private let onStartupError: (@MainActor @Sendable (String) -> Void)?
    private var runTask: Task<Void, Never>?

    private(set) var startupError: String?
    /// The port the server is listening on, once it is. The one asked for, or the
    /// one the system chose for port 0, which is how a test gets a free port with
    /// no race.
    package private(set) var boundPort: Int?

    /// - Parameters:
    ///   - host: the address to bind, every interface unless a test binds
    ///     loopback only.
    ///   - closeGrace: how long the server waits for a client to close after the
    ///     last frame (the notice to an old client, `ended` to a version 2 viewer)
    ///     before it closes itself. Shorter only in a test.
    ///   - control: what serves the control channel, the source and the dispatcher
    ///     the local control server has too. Nil for a server with no control
    ///     channel (see `RemoteControlChannel`), which only a test makes.
    package init(store: ProjectStore, streamer: any ScreenStreaming,
         token: RemoteAccessToken, host: String = "0.0.0.0", port: Int = RemoteServer.defaultPort,
         closeGrace: Duration = RemoteServer.defaultCloseGrace,
         control: RemoteControlChannel? = nil,
         onStartupError: (@MainActor @Sendable (String) -> Void)? = nil) {
        self.store = store
        self.streamer = streamer
        self.token = token
        self.host = host
        self.port = port
        self.closeGrace = closeGrace
        self.control = control
        self.onStartupError = onStartupError
    }

    package func start() async {
        guard runTask == nil else { return }
        let expected = token.value
        let host = self.host
        let store = self.store
        let streamer = self.streamer
        let closeGrace = self.closeGrace
        let control = self.control
        let controlConnections = self.controlConnections
        controlConnections.start()

        // HTTP routes.
        let router = Router()
        router.get("/") { _, _ -> Response in
            Self.fileResponse(resource: "remote_index", ext: "html", contentType: "text/html; charset=utf-8")
        }
        router.get("vendor/xterm.js") { _, _ -> Response in
            Self.fileResponse(resource: "xterm", ext: "js", contentType: "application/javascript")
        }
        router.get("vendor/xterm.css") { _, _ -> Response in
            Self.fileResponse(resource: "xterm", ext: "css", contentType: "text/css")
        }
        router.get("api/sessions") { request, _ -> Response in
            guard Self.tokenOK(request, expected: expected) else {
                return Response(status: .unauthorized)
            }
            let data = await MainActor.run { () -> Data? in
                let payload = RemoteSessionList.json(projects: store.projects,
                                                     liveLabels: store.liveLabels)
                return try? JSONSerialization.data(withJSONObject: payload)
            }
            guard let data else { return Response(status: .internalServerError) }
            return Response(status: .ok,
                            headers: [.contentType: "application/json"],
                            body: ResponseBody(byteBuffer: ByteBuffer(data: data)))
        }
        // What a client of the control channel asks after a link dropped, to tell a
        // wrong token (401) from a host it cannot reach, and a server with no
        // control channel (404) from one that has it.
        router.get("api/hello") { request, _ -> Response in
            guard Self.tokenOK(request, expected: expected) else { return Response(status: .unauthorized) }
            guard let control else { return Response(status: .notFound) }
            return Self.jsonResponse(#"{"protocol":\#(control.version)}"#)
        }

        // WebSocket route, token checked at upgrade time. Protocol version 2; see
        // `docs/remote-access.md`, "The terminal stream (protocol version 2)".
        let wsRouter = Router(context: RemoteSocketContext.self)
        wsRouter.ws("attach",
            shouldUpgrade: { request, _ in
                Self.tokenOK(request, expected: expected) ? .upgrade([:]) : .dontUpgrade
            },
            onUpgrade: { inbound, outbound, context in
                let request = context.request
                // The version first: an old client is recognised by its missing
                // `protocol` parameter and is told to update, not attached.
                guard let version = Self.query(request, "protocol") else {
                    await Self.exchange(on: inbound, outbound: outbound, grace: closeGrace, write: {
                        do {
                            for text in Self.oldClientNotice { try await outbound.write(.text(text)) }
                        } catch { return false }
                        return true
                    }, read: { _ in })
                    return
                }
                guard version == String(StreamProtocol.version) else {
                    let refusal = StreamMessage.error(
                        code: "protocol",
                        message: "This Mac speaks terminal stream protocol version \(StreamProtocol.version).")
                    try? await Self.write(refusal, to: outbound)
                    return
                }
                // Answered rather than closed in silence: a client that is told
                // nothing reports a lost connection and may reconnect, forever.
                guard let session = Self.query(request, "session") else {
                    let refusal = StreamMessage.error(
                        code: "session", message: "No terminal session was named.")
                    try? await Self.write(refusal, to: outbound)
                    return
                }
                let resize = Self.query(request, "resize").flatMap(ResizeMode.init(rawValue:)) ?? .repaint
                await Self.serve(session: session, resize: resize, streamer: streamer,
                                 inbound: inbound, outbound: outbound, grace: closeGrace)
            })

        // The control channel, see `docs/remote-access.md`, "The control channel".
        wsRouter.ws("control",
            shouldUpgrade: { request, _ in
                guard Self.tokenOK(request, expected: expected) else { return .dontUpgrade }
                // A server with no control channel is asked for it: refused, as a
                // route that does not exist would be.
                return control == nil ? .dontUpgrade : .upgrade([:])
            },
            onUpgrade: { inbound, outbound, context in
                // No `protocol` in the query is a client from before the channel,
                // which waits for a snapshot nobody sends any more. It is told
                // nothing in a language it could read: returning here closes the
                // socket with an ordinary close frame and no message before it.
                guard let control, let version = Self.query(context.request, "protocol") else { return }
                guard version == String(control.version) else {
                    // Answered before any message, and through `exchange`: the
                    // client closes when it reads the `hello`, and only one that
                    // has not after the grace is sent the close frame. A close
                    // sent with the `hello` can cost a URLSession client the
                    // `hello` (see `exchange`), and a client that sees only a
                    // drop takes the server for unreachable and tries again.
                    let hello = ControlCodec.text(for: .hello(protocolVersion: control.version))
                    await Self.exchange(on: inbound, outbound: outbound, grace: closeGrace, write: {
                        (try? await outbound.write(.text(hello))) != nil
                    }, read: { _ in })
                    return
                }
                await ControlWebSocket.serve(inbound: inbound, outbound: outbound,
                                             channel: context.requestContext.channel,
                                             control: control, connections: controlConnections)
            })

        let application = Application(
            router: router,
            server: .http1WebSocketUpgrade(
                webSocketRouter: wsRouter,
                configuration: .init(ws: WebSocketServerConfiguration(
                    maxFrameSize: Self.maxInboundFrame,
                    // Documented in docs/remote-access.md, so pinned rather than left to
                    // the library's default (the same today): a viewer that has not
                    // answered one ping when the next is due is closed with 1001.
                    autoPing: .enabled(timePeriod: .seconds(30))))),
            configuration: ApplicationConfiguration(
                address: .hostname(host, port: port),
                serverName: "wietty-remote"),
            onServerRunning: { [weak self] channel in
                let port = channel.localAddress?.port
                // Not after a stop that came first.
                await MainActor.run { if self?.runTask != nil { self?.boundPort = port } }
            },
            logger: Logger(label: "wietty.remote", factory: { _ in SwiftLogNoOpLogHandler() }))

        runTask = Task {
            do { try await application.runService() }
            catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self.startupError = message
                    self.onStartupError?(message)
                }
            }
        }
    }

    package func stop() {
        // Before anything else: every session of the control channel is ended by
        // the time this returns, so nothing is written for this server after it.
        controlConnections.stop()
        runTask?.cancel()
        runTask = nil
        boundPort = nil
    }

    // MARK: - The attach route

    /// The largest frame, and the largest message, a viewer may send: input, so a
    /// paste. One mebibyte, in bytes as they come over the socket. A larger frame
    /// is refused with a close of 1009 (message too big). A message in several
    /// frames that comes to more ends the socket with an ordinary close (1000), as
    /// it always did. Outbound has no limit: a frame is written whole, whatever its
    /// size, which a snapshot of a full history needs.
    package nonisolated static let maxInboundMessage = 1 << 20

    /// The largest frame the socket itself accepts, on every WebSocket route: the
    /// library has one limit for the server, and the control channel needs it above
    /// `ControlProtocol.maxMessageSize`, so that a message of that size arrives and
    /// one somewhat above it can still be answered `invalid` by its id. Twice the
    /// control channel's limit, 8 MiB; a larger frame makes the library close the
    /// socket with 1009. `/attach` holds its own, smaller limit in `exchange`, which
    /// costs it one thing the socket's limit gave: a frame above its megabyte is
    /// taken in whole, up to this limit, before it is refused.
    package nonisolated static let maxInboundFrame = 2 * ControlProtocol.maxMessageSize

    /// What a client with no `protocol` parameter is sent: version 1 text frames,
    /// built by hand because version 1 has no type left in the code. A version 1
    /// client decodes `type`, and `vt` for a `data` message, and shows the text in
    /// its terminal; `ended` then shows the session as ended.
    package nonisolated static let oldClientNotice: [String] = {
        let text = "\r\n\u{1B}[31mThis app is too old for this Mac. Update Wietty on this device.\u{1B}[0m\r\n"
        func json(_ object: [String: String]) -> String {
            let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data ?? Data(), as: UTF8.self)
        }
        return [json(["type": "data", "vt": text]), json(["type": "ended"])]
    }()

    /// How long a client is given to close after the last frame the server writes to
    /// it, the notice to an old client or `ended` to a version 2 viewer.
    package nonisolated static let defaultCloseGrace: Duration = .seconds(10)

    /// One socket's exchange, from the first frame the server writes to the close.
    ///
    /// `write` is the only thing that writes to the socket. It returns true once it
    /// has written the last frame, and false when it stops for any other reason (a
    /// write failed, its source finished, the handler was cancelled). `read` is
    /// handed each frame the client sends until the last frame is written; after it,
    /// what the client sends is dropped. The two run side by side, and whichever
    /// ends first cancels the other. Returning lets the library send the close frame
    /// and close the socket. Cancelling the handler (the server stopping) ends it at
    /// once.
    ///
    /// **After the last frame the close is left to the client**, which closes when it
    /// reads that frame: the old client on `ended`, the package's
    /// `TerminalStreamConnection` and the browser on `ended` or `error`. Only a
    /// client that has not closed after `grace` is closed by the server. A close the
    /// server sends right after the last frame can be read by the client's
    /// `URLSessionWebSocketTask` ahead of frames it has not handed over yet (it is
    /// when they arrive together, as the notice does with the answer to the
    /// upgrade, and as `hello` and `ended` do for a session that is gone). The task
    /// answers it, the server drops the connection, and the next thing the client
    /// sends (held input, a held claim, a keystroke) fails the task, which then hands
    /// its next receive that error instead of the frames it holds: the client loses
    /// `ended` and reports a lost connection, and an owner that reconnects on a lost
    /// connection tries again.
    ///
    /// A refusal (`error`) is not routed through here: the server writes it and closes
    /// at once. The package's client sends nothing before the `hello`, so there is no
    /// send to fail, and the browser's `WebSocket` hands over every message before it
    /// reports the close.
    ///
    /// A frame above `maxInboundMessage` ends the exchange with a close of 1009,
    /// whether or not the last frame is written. The socket's own limit used to be
    /// that number and is the control channel's now (`maxInboundFrame`), so the
    /// limit of this route is held here, by `SocketMessages`, which counts the
    /// bytes of a frame and not the characters of the text made of them.
    private nonisolated static func exchange(on inbound: WebSocketInboundStream,
                                             outbound: WebSocketOutboundWriter, grace: Duration,
                                             write: @escaping @Sendable () async -> Bool,
                                             read: @escaping @Sendable (WebSocketMessage) -> Void) async {
        let lastWritten = OSAllocatedUnfairLock(initialState: false)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                guard await write() else { return }
                lastWritten.withLock { $0 = true }
                try? await Task.sleep(for: grace)
            }
            group.addTask {
                var messages = SocketMessages(inbound, maxFrame: maxInboundMessage,
                                              maxMessage: maxInboundMessage)
                while true {
                    switch await messages.next() {
                    case let .message(frame):
                        if !lastWritten.withLock({ $0 }) { read(frame) }
                    case .frameTooLarge:
                        try? await outbound.close(.messageTooLarge, reason: nil)
                        return
                    case .messageTooLarge, .end:
                        return
                    }
                }
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// One accepted version 2 viewer, from the hello to the close.
    ///
    /// The writer drains the viewer's queue in order and is done once it has written
    /// `ended`, which is the last frame: the close is then left to the client (see
    /// `exchange`). It also stops when a write fails or the queue is finished. The
    /// reader hands input and claims to the streamer, and stops when the client
    /// closes, the socket fails or a message is too large. Then the viewer is closed
    /// (detached, queue finished).
    ///
    /// Every way a viewer is sent `ended` comes through here alike: a session that is
    /// gone when the viewer attaches (`hello` and `ended` together), and a session
    /// that ends while it is streamed.
    private nonisolated static func serve(session: String, resize: ResizeMode,
                                          streamer: any ScreenStreaming,
                                          inbound: WebSocketInboundStream,
                                          outbound: WebSocketOutboundWriter,
                                          grace: Duration) async {
        let viewer = AttachedViewer(
            streamer: streamer, session: session, resize: resize,
            greeting: .hello(protocolVersion: StreamProtocol.version, session: nil, resize: nil))
        await exchange(on: inbound, outbound: outbound, grace: grace, write: {
            while let message = await viewer.queue.next() {
                do { try await write(message, to: outbound) } catch { return false }
                if message == .ended { return true }
            }
            return false
        }, read: { frame in
            let decoded: StreamMessage? = switch frame {
            case let .text(text): StreamCodec.message(from: .text(text))
            case let .binary(buffer):
                StreamCodec.message(from: .binary(Array(buffer.readableBytesView)))
            }
            switch decoded {
            case let .data(bytes) where !bytes.isEmpty:
                streamer.send(session: session, bytes: bytes)
            case let .resize(cols, rows, _):
                // A claim: the hub resizes the terminal and answers it with
                // exactly one `resize` carrying `own: true`.
                viewer.claim(cols: cols, rows: rows)
            default:
                break
            }
        })
        viewer.close()
    }

    private nonisolated static func write(_ message: StreamMessage,
                                          to outbound: WebSocketOutboundWriter) async throws {
        switch StreamCodec.webSocketFrame(for: message) {
        case let .text(text): try await outbound.write(.text(text))
        case let .binary(bytes): try await outbound.write(.binary(ByteBuffer(bytes: bytes)))
        }
    }

    // MARK: - Helpers

    private nonisolated static func tokenOK(_ request: Request, expected: String) -> Bool {
        isAuthorized(token: query(request, "token"), expected: expected)
    }

    /// Pure comparison at the heart of the LAN control server's auth boundary.
    /// A missing/empty `expected` token must never be satisfied by a missing
    /// or empty client token, so this rejects unconditionally in that case.
    package nonisolated static func isAuthorized(token: String?, expected: String) -> Bool {
        !expected.isEmpty && token == expected
    }

    private nonisolated static func query(_ request: Request, _ name: String) -> String? {
        request.uri.queryParameters[name[...]].map(String.init)
    }

    private nonisolated static func fileResponse(resource: String, ext: String, contentType: String) -> Response {
        guard let url = Bundle.main.url(forResource: resource, withExtension: ext),
              let data = try? Data(contentsOf: url) else {
            return Response(status: .notFound)
        }
        return Response(status: .ok,
                        headers: [.contentType: contentType],
                        body: ResponseBody(byteBuffer: ByteBuffer(data: data)))
    }

    private nonisolated static func jsonResponse(_ json: String) -> Response {
        Response(status: .ok,
                headers: [.contentType: "application/json"],
                body: ResponseBody(byteBuffer: ByteBuffer(string: json)))
    }
}
