import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// A real WebSocket client of `WS /control` on a real socket, every wait bounded.
final class ControlWebSocketClient: @unchecked Sendable {
    let task: URLSessionWebSocketTask
    private let session: URLSession
    private let lock = NSLock()
    private var timedOutFlag = false
    /// A receive gave up waiting, so a failed receive says nothing about the server.
    var timedOut: Bool { lock.withLock { timedOutFlag } }

    init(url: URL) {
        session = URLSession(configuration: .ephemeral)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = ControlProtocol.maxMessageSize
        task.resume()
    }

    /// The next frame. One that never comes fails the test after ten seconds and
    /// does not hang the suite: the socket is cancelled, which fails the receive.
    func receive() async throws -> URLSessionWebSocketTask.Message {
        let task = self.task
        let watchdog = Task { [self] in
            try await Task.sleep(for: .seconds(10))
            lock.withLock { timedOutFlag = true }
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { watchdog.cancel() }
        return try await task.receive()
    }

    func text() async throws -> String? {
        if case let .string(text) = try await receive() { return text }
        return nil
    }

    /// The next frame as a message, nil for a frame that is none.
    func next() async throws -> ControlMessage? {
        try await text().flatMap(ControlCodec.message(fromText:))
    }

    /// The next `workspaces` part: a session writes its parts in sorted name order,
    /// so the `agents`, `config`, `groups` and `jobs` parts come first and are skipped here.
    func nextWorkspaces() async throws -> ControlMessage? {
        let message = try await next()
        if case .state(ControlPart.agents, _)? = message { return try await nextWorkspaces() }
        if case .state(ControlPart.config, _)? = message { return try await nextWorkspaces() }
        if case .state(ControlPart.groups, _)? = message { return try await nextWorkspaces() }
        if case .state(ControlPart.jobs, _)? = message { return try await nextWorkspaces() }
        return message
    }

    func send(_ message: ControlMessage) async throws {
        try await task.send(.string(ControlCodec.text(for: message)))
    }

    func send(text: String) async throws {
        try await task.send(.string(text))
    }

    /// The code of the close frame the server ended the socket with, or nil when
    /// it sent a frame instead, the wait ran out, or the socket ended with no
    /// close frame (a reset leaves the code `.invalid`).
    func closeCode() async -> URLSessionWebSocketTask.CloseCode? {
        do {
            _ = try await receive()
            return nil
        } catch {
            guard !timedOut, task.closeCode != .invalid else { return nil }
            return task.closeCode
        }
    }

    /// Whether the socket ended, with or without a close frame.
    func ends() async -> Bool {
        do {
            _ = try await receive()
            return false
        } catch {
            return !timedOut
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

/// A WebSocket client on a plain TCP socket that reads only when asked to, which
/// `URLSessionWebSocketTask` cannot be: it takes frames off the socket whether or
/// not anybody receives them. Its receive buffer is small and fixed, so what the
/// server writes backs up at once.
final class UnreadingWebSocketClient: @unchecked Sendable {
    private let fd: Int32
    private var open = true
    /// The status of the answer to the upgrade, 101 when it was upgraded.
    private(set) var status = -1

    /// - Parameter upgraded: whether an answer other than 101 is thrown. A test of
    ///   a refusal passes false and reads `status`.
    init(port: Int, pathAndQuery: String, upgraded: Bool = true) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var suppress: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppress, socklen_t(MemoryLayout<Int32>.size))
        var small: Int32 = 4096
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        // A server that stopped reading fails a send and does not hold the test.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw LocalSocketError.socketFailed(code)
        }
        let request = "GET \(pathAndQuery) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\n"
            + "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            + "Sec-WebSocket-Version: 13\r\n\r\n"
        guard sendRaw(Array(request.utf8)) else { throw LocalSocketError.socketFailed(EPIPE) }
        // The answer to the upgrade, byte by byte up to its blank line, so nothing
        // of what follows it is read.
        var head: [UInt8] = []
        let deadline = Date().addingTimeInterval(10)
        while !head.suffix(4).elementsEqual([13, 10, 13, 10]) {
            guard Date() < deadline else { throw LocalSocketError.socketFailed(ETIMEDOUT) }
            var readable = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&readable, 1, 200) > 0 else { continue }
            var byte: UInt8 = 0
            guard Darwin.read(fd, &byte, 1) == 1 else { throw LocalSocketError.socketFailed(ECONNRESET) }
            head.append(byte)
        }
        // "HTTP/1.1 101 Switching Protocols"
        status = Int(String(decoding: head, as: UTF8.self).split(separator: " ").dropFirst().first ?? "") ?? -1
        guard status == 101 || !upgraded else { throw LocalSocketError.socketFailed(ECONNREFUSED) }
    }

    deinit { close() }

    func close() {
        guard open else { return }
        open = false
        Darwin.close(fd)
    }

    @discardableResult
    private func sendRaw(_ bytes: [UInt8]) -> Bool {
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

    static let text: UInt8 = 0x1
    static let continuation: UInt8 = 0x0
    static let closeFrame: UInt8 = 0x8
    static let ping: UInt8 = 0x9
    static let pong: UInt8 = 0xA

    /// One masked frame, as a client has to send it. The mask is zeros, which is a
    /// mask like any other and leaves a large payload as it is.
    static func frame(opcode: UInt8 = text, fin: Bool = true, _ payload: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = [(fin ? 0x80 : 0) | opcode]
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else if payload.count < 1 << 16 {
            frame += [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        } else {
            frame.append(0x80 | 127)
            frame += (0..<8).reversed().map { UInt8((payload.count >> ($0 * 8)) & 0xFF) }
        }
        return frame + [0, 0, 0, 0] + payload
    }

    static func frame(_ text: String) -> [UInt8] {
        frame(Array(text.utf8))
    }

    @discardableResult
    func send(frame: [UInt8]) -> Bool {
        sendRaw(frame)
    }

    /// Exactly `count` bytes, or nil when the socket ends or `deadline` passes first.
    private func read(_ count: Int, until deadline: Date) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var filled = 0
        while filled < count {
            guard Date() < deadline else { return nil }
            var readable = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&readable, 1, 200) > 0 else { continue }
            let got = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + filled, count - filled) }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return nil }
            filled += got
        }
        return bytes
    }

    /// The next frame of the server, whatever its kind, or nil when the socket ends
    /// or nothing comes in time.
    func readFrame(within seconds: Double = 10) -> (opcode: UInt8, payload: [UInt8])? {
        let deadline = Date().addingTimeInterval(seconds)
        guard let head = read(2, until: deadline) else { return nil }
        var length = Int(head[1] & 0x7F)
        if length == 126 {
            guard let more = read(2, until: deadline) else { return nil }
            length = more.reduce(0) { $0 << 8 | Int($1) }
        } else if length == 127 {
            guard let more = read(8, until: deadline) else { return nil }
            length = more.reduce(0) { $0 << 8 | Int($1) }
        }
        guard let payload = read(length, until: deadline) else { return nil }
        return (head[0] & 0x0F, payload)
    }

    /// The code of the next frame when it is a close frame.
    func readCloseCode(within seconds: Double = 10) -> Int? {
        guard let frame = readFrame(within: seconds), frame.opcode == Self.closeFrame,
              frame.payload.count >= 2 else { return nil }
        return Int(frame.payload[0]) << 8 | Int(frame.payload[1])
    }

    @discardableResult
    func send(_ messages: [ControlMessage]) -> Bool {
        sendRaw(messages.flatMap { Self.frame(ControlCodec.text(for: $0)) })
    }

    /// Reads until the server ends the connection or `seconds` pass: whether it
    /// ended, and how many bytes came first.
    func readToEnd(within seconds: Double = 10) -> (ended: Bool, bytes: Int) {
        let deadline = Date().addingTimeInterval(seconds)
        var total = 0
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while Date() < deadline {
            var readable = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&readable, 1, 200) > 0 else { continue }
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return (true, total) }
            total += count
        }
        return (false, total)
    }
}

/// A store with one workspace, and a `RemoteServer` on a loopback port the system
/// chose, with a throwaway token.
@MainActor
final class RemoteControlFixture {
    let store: ProjectStore
    let fake = FakeTerminalService()
    let git = FakeGitInfoProvider()
    let source: ControlStateSource
    let dispatcher: ControlDispatcher
    /// Made when `events` is asked for, and handed to the channel.
    let events: ControlEventHub?
    let token: RemoteAccessToken
    private(set) var server: RemoteServer
    private(set) var port = 0
    private let suite: String
    private let makeServer: @MainActor (Int) -> RemoteServer

    /// - Parameters:
    ///   - rows: declared rows with a label of `rowBytes` each, to make the `workspaces` part
    ///     larger than the socket's buffers.
    ///   - served: false for a server made with no control channel.
    ///   - events: true for a channel that is handed a `ControlEventHub`, as the app's is.
    init(rows: Int = 0, rowBytes: Int = 200_000, writeDeadline: Duration = .seconds(5),
         maxMessagesWaiting: Int = LocalControlServer.maxMessagesWaiting,
         version: Int = ControlProtocol.version,
         closeGrace: Duration = RemoteServer.defaultCloseGrace, served: Bool = true,
         events withEvents: Bool = false) async throws {
        suite = "test.remote.control.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ProjectStore(defaults: defaults, service: fake, gitProvider: git)
        try store.addProject(url: folder)
        // The workspace's own name carries the bytes: it is in the `workspaces` part and in no other,
        // where a row's slot is in the `config` part too (and a terminal row's rename sets its slot).
        if rows > 0 {
            store.renameWorkspace(store.projects[0], to: String(repeating: "r", count: rowBytes * rows))
        }
        let source = ControlStateSource(store: store)
        try PaddedStateCheck.verify(source, padded: rows > 0)
        let dispatcher = ControlDispatcher(store: store)
        let token = RemoteAccessToken.temporary()
        let events = withEvents ? ControlEventHub(store: store) : nil
        let control = served
            ? RemoteControlChannel(source: source, dispatcher: dispatcher, events: events,
                                   writeDeadline: writeDeadline,
                                   maxMessagesWaiting: maxMessagesWaiting, version: version)
            : nil
        makeServer = { port in
            RemoteServer(store: store, streamer: LocalFakeStreamer(), token: token,
                         host: "127.0.0.1", port: port, closeGrace: closeGrace, control: control)
        }
        self.store = store
        self.source = source
        self.dispatcher = dispatcher
        self.events = events
        self.token = token
        server = makeServer(0)
        try await listen()
    }

    private func listen() async throws {
        await server.start()
        let deadline = ContinuousClock.now + .seconds(10)
        while server.boundPort == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        port = try #require(server.boundPort)
    }

    /// Stops the server. Every control session is ended when this returns.
    func stopServer() {
        server.stop()
    }

    /// A new server on the port the first one had, as a Mac that comes back has.
    func startServerAgain() async throws {
        let wanted = port
        let deadline = ContinuousClock.now + .seconds(10)
        // The port may still be the old listener's for a moment.
        while true {
            server = makeServer(wanted)
            await server.start()
            // A bind that failed is not told here, so each try is given half a second.
            let tryUntil = ContinuousClock.now + .milliseconds(500)
            while server.boundPort == nil, ContinuousClock.now < tryUntil {
                try await Task.sleep(for: .milliseconds(5))
            }
            if server.boundPort != nil { return }
            server.stop()
            guard ContinuousClock.now < deadline else {
                Issue.record("the server did not come back on its port")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func shutDown() {
        server.stop()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    var connection: RemoteConnection {
        RemoteConnection(id: UUID(), name: "test", host: "127.0.0.1", port: port, token: token.value)
    }

    /// `WS /control` with `query` after the token.
    func controlURL(_ query: String = "&protocol=1", token: String? = nil) -> URL {
        URL(string: "ws://127.0.0.1:\(port)/control?token=\(token ?? self.token.value)\(query)")!
    }

    var config: ControlMessage? {
        source.parts()[ControlPart.config].map { .state(part: ControlPart.config, value: $0) }
    }

    var workspaces: ControlMessage? {
        source.parts()[ControlPart.workspaces].map { .state(part: ControlPart.workspaces, value: $0) }
    }

    var openRequestParams: Data {
        (try? ControlJSON.encode(TerminalOpenParams(workspace: store.projects[0].id, kind: "terminal"))) ?? Data()
    }

    var sessionsMade: Int { server.controlConnections.sessionsMade }
    var sessionsEnded: Int { server.controlConnections.sessionsEnded }
    var connectionCount: Int { server.controlConnections.count }

    /// Every session made was ended, and the source has nobody left.
    var everySessionEnded: Bool {
        sessionsMade == sessionsEnded && connectionCount == 0 && source.subscriberCount == 0
    }
}

/// The control channel on `WS /control` and its probe, against a real
/// `RemoteServer` on 127.0.0.1 with a throwaway token and real sockets.
@Suite @MainActor struct RemoteControlRouteTests {
    private let hello = ControlMessage.hello(protocolVersion: ControlProtocol.version)

    /// A request that changes nothing and is answered `not-found`.
    private func stopOfNothing(id: Int) -> ControlMessage {
        .request(id: id, method: ControlMethod.terminalStop,
                 params: (try? ControlJSON.encode(TerminalParams(terminal: UUID()))) ?? Data())
    }

    private func answerToNothing(id: Int) -> ControlMessage {
        .response(id: id, outcome: .failure(ControlError(code: "not-found", message: "No terminal has that id.")))
    }

    /// A client past its handshake: it has read the `hello` and the first state.
    private func connected(to fixture: RemoteControlFixture,
                           sourceLocation: SourceLocation = #_sourceLocation) async throws -> ControlWebSocketClient {
        let client = ControlWebSocketClient(url: fixture.controlURL())
        try await client.send(hello)
        #expect(try await client.next() == hello, sourceLocation: sourceLocation)
        #expect(try await client.nextWorkspaces() == fixture.workspaces, sourceLocation: sourceLocation)
        return client
    }

    private func get(_ path: String, port: Int, token: String?) async throws -> (status: Int, body: String) {
        let query = token.map { "?token=\($0)" } ?? ""
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/\(path)\(query)")))
        request.timeoutInterval = 10
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: data, as: UTF8.self))
    }

    // MARK: The handshake

    @Test func aHelloIsAnsweredAndTheWorkspacesFollow() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = ControlWebSocketClient(url: fixture.controlURL())
        defer { client.close() }

        try await client.send(hello)
        #expect(try await client.text() == #"{"type":"hello","protocol":1}"#)
        let state = try #require(fixture.workspaces)
        #expect(try await client.nextWorkspaces() == state)
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }
        #expect(fixture.sessionsMade == 1)
    }

    /// Another version in the query is answered before any message: the server's
    /// `hello`, and then a close frame once the grace is over, not a reset. No
    /// session is made for it.
    @Test(arguments: ["&protocol=2", "&protocol=0", "&protocol=one", "&protocol=", "&protocol=01"])
    func anotherVersionInTheQueryIsAnsweredHelloAndClosedWithAFrame(query: String) async throws {
        let fixture = try await RemoteControlFixture(closeGrace: .milliseconds(100))
        defer { fixture.shutDown() }
        let client = ControlWebSocketClient(url: fixture.controlURL(query))
        defer { client.close() }

        #expect(try await client.next() == hello)
        #expect(await client.closeCode() == .normalClosure)
        #expect(fixture.sessionsMade == 0)
        #expect(fixture.source.subscriberCount == 0)
    }

    /// The close is left to the client, as the package's client closes when it
    /// reads the `hello`. With a grace of a minute, the frame after the `hello` is
    /// the pong that answers the client's ping: a close the server had sent on its
    /// own would have come before it.
    @Test func afterTheHelloOfAnotherVersionTheCloseIsLeftToTheClient() async throws {
        let fixture = try await RemoteControlFixture(closeGrace: .seconds(60))
        defer { fixture.shutDown() }
        let client = try UnreadingWebSocketClient(port: fixture.port,
                                                  pathAndQuery: "/control?token=\(fixture.token.value)&protocol=2")
        let frames = await Task.detached { () -> [UInt8?] in
            let first = client.readFrame()
            client.send(frame: UnreadingWebSocketClient.frame(opcode: UnreadingWebSocketClient.ping, [7]))
            let second = client.readFrame()
            // The client closes, and the server answers its close.
            client.send(frame: UnreadingWebSocketClient.frame(opcode: UnreadingWebSocketClient.closeFrame, [0x03, 0xE8]))
            return [first?.opcode, second?.opcode, client.readFrame()?.opcode]
        }.value
        #expect(frames == [UnreadingWebSocketClient.text, UnreadingWebSocketClient.pong,
                           UnreadingWebSocketClient.closeFrame])
    }

    /// Another version in the client's `hello`: the session answers and closes, and
    /// the answer arrives before the close frame does.
    @Test func anotherVersionInTheHelloIsAnsweredAndClosedWithAFrame() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = ControlWebSocketClient(url: fixture.controlURL())
        defer { client.close() }

        try await client.send(.hello(protocolVersion: ControlProtocol.version + 1))
        #expect(try await client.next() == hello)
        #expect(await client.closeCode() == .normalClosure)
        await controlUntil("the session ending") { fixture.sessionsMade == 1 && fixture.everySessionEnded }
    }

    @Test func aRequestBeforeHelloClosesWithNoAnswer() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = ControlWebSocketClient(url: fixture.controlURL())
        defer { client.close() }

        try await client.send(stopOfNothing(id: 1))
        #expect(await client.closeCode() == .normalClosure)
        await controlUntil("the session ending") { fixture.sessionsMade == 1 && fixture.everySessionEnded }
    }

    // MARK: Requests and state

    @Test func aRequestIsAnsweredAfterTheStateItProduced() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }
        let before = fixture.workspaces

        try await client.send(.request(id: 7, method: ControlMethod.terminalOpen, params: fixture.openRequestParams))
        // The row is in the `config` part too, which is written before the `workspaces` part.
        let config = try await client.next()
        let first = try await client.next()
        let second = try await client.next()
        #expect(fixture.workspaces != before)
        #expect(config == fixture.config)
        #expect(first == fixture.workspaces)
        guard case let .response(id, .success(result)) = second else {
            Issue.record("the second message was no successful response")
            return
        }
        #expect(id == 7)
        let opened = try ControlJSON.decode(TerminalOpenResult.self, from: result)
        #expect(opened.terminal == fixture.store.projects[0].terminals.first?.id)
    }

    /// A change while the connection is idle is sent, and so is the next one: the
    /// route said `writable()` after each state had left its queue.
    @Test func stateChangesAreSentOneAfterTheOther() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }

        for slot in ["one", "two", "three"] {
            fixture.store.declareTerminalRow(slot: slot, for: fixture.store.projects[0].id)
            let state = fixture.workspaces
            #expect(try await client.nextWorkspaces() == state)
        }
    }

    /// A part of a megabyte goes out in frames of 32 KiB and arrives as one message.
    @Test func aLargePartArrivesWhole() async throws {
        let fixture = try await RemoteControlFixture(rows: 6)
        defer { fixture.shutDown() }
        let part = try #require(fixture.source.parts()[ControlPart.workspaces])
        #expect(part.count > 1 << 20)
        let client = try await connected(to: fixture)
        client.close()
    }

    @Test func requestsSentInOneGoAreAnsweredInOrder() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }

        for id in 1...40 { client.task.send(.string(ControlCodec.text(for: stopOfNothing(id: id)))) { _ in } }
        for id in 1...40 { #expect(try await client.next() == answerToNothing(id: id)) }
    }

    // MARK: Frames that are no message

    @Test func anUnparsedFrameWithAnIdIsAnsweredInvalid() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }

        // A request with no method.
        try await client.send(text: #"{"type":"request","id":9}"#)
        guard case let .response(id, .failure(error)) = try await client.next() else {
            Issue.record("no failure came")
            return
        }
        #expect(id == 9)
        #expect(error.code == "invalid")
    }

    /// Each of these is ignored, and the request behind it is answered.
    @Test func framesThatAreNoMessageAndBinaryFramesAreIgnored() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }

        try await client.send(text: "nonsense")
        try await client.send(text: #"{"type":"request"}"#)
        try await client.send(text: #"{"type":"event","name":"later"}"#)
        // Binary, also with a request in it.
        try await client.task.send(.data(Data([0xFF, 0xFE, 0x80])))
        try await client.task.send(.data(Data(ControlCodec.text(for: stopOfNothing(id: 5)).utf8)))
        try await client.send(stopOfNothing(id: 3))
        #expect(try await client.next() == answerToNothing(id: 3))
        #expect(fixture.sessionsEnded == 0)
    }

    private func request(id: Int, ofSize size: Int) -> String {
        let head = #"{"type":"request","id":\#(id),"method":""#
        return head + String(repeating: "x", count: size - head.utf8.count - 2) + #""}"#
    }

    /// The largest text that is still a message is read as one.
    @Test func aTextOfExactlyTheLimitIsRead() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }

        try await client.send(text: request(id: 4, ofSize: ControlProtocol.maxMessageSize))
        guard case let .response(id, .failure(error)) = try await client.next() else {
            Issue.record("no failure came")
            return
        }
        #expect(id == 4)
        #expect(error.code == "unknown-method")
    }

    /// One byte more is no message, and is answered `invalid` by its id. The
    /// connection stays.
    @Test func aTextAboveTheLimitIsAnsweredInvalidByItsId() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }

        try await client.send(text: request(id: 4, ofSize: ControlProtocol.maxMessageSize + 1))
        guard case let .response(id, .failure(error)) = try await client.next() else {
            Issue.record("no failure came")
            return
        }
        #expect(id == 4)
        #expect(error.code == "invalid")
        try await client.send(stopOfNothing(id: 5))
        #expect(try await client.next() == answerToNothing(id: 5))
    }

    /// A frame above what the socket accepts ends the connection, and its session.
    @Test func aFrameAboveTheSocketsLimitEndsTheConnection() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }

        // The server may close while the frame is still being written, so the send can fail.
        try? await client.send(text: request(id: 4, ofSize: RemoteServer.maxInboundFrame + 1))
        #expect(await client.closeCode() == .messageTooBig)
        await controlUntil("the session ending") { fixture.sessionsMade == 1 && fixture.everySessionEnded }
    }

    /// The socket's frame limit went up for the control channel. `/attach` still
    /// refuses a frame above its own megabyte, with the close it always gave.
    @Test func theAttachRouteStillRefusesAFrameAboveItsMegabyte() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let url = try #require(URL(string: "ws://127.0.0.1:\(fixture.port)/attach?token=\(fixture.token.value)"
            + "&session=gt:none&protocol=\(StreamProtocol.version)"))
        let client = ControlWebSocketClient(url: url)
        defer { client.close() }
        #expect(try await client.text()?.contains(#""type":"hello""#) == true)

        // The server may close while the frame is still being written, so the send can fail.
        try? await client.task.send(.data(Data(count: RemoteServer.maxInboundMessage + 1)))
        var code: URLSessionWebSocketTask.CloseCode?
        // Whatever the streamer still had for this viewer comes first.
        for _ in 0..<8 where code == nil {
            do { _ = try await client.receive() } catch { code = client.task.closeCode }
        }
        #expect(code == .messageTooBig)
    }

    /// A message in several frames, each within the socket's limit, that comes to
    /// more than it: closed with 1009 too, which the library leaves to the route.
    @Test func aMessageInSeveralFramesAboveTheLimitIsClosedAsTooBig() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try UnreadingWebSocketClient(port: fixture.port,
                                                  pathAndQuery: "/control?token=\(fixture.token.value)&protocol=1")
        let code = await Task.detached { () -> Int? in
            let half = [UInt8](repeating: UInt8(ascii: "x"), count: RemoteServer.maxInboundFrame / 2 + 1)
            client.send(frame: UnreadingWebSocketClient.frame(fin: false, half))
            client.send(frame: UnreadingWebSocketClient.frame(opcode: UnreadingWebSocketClient.continuation, half))
            return client.readCloseCode()
        }.value
        #expect(code == 1009)
        await controlUntil("the session ending") { fixture.sessionsMade == 1 && fixture.everySessionEnded }
    }

    /// `/attach` counts the bytes of a text frame, not the characters made of them:
    /// 400 KiB of bytes that are no UTF-8 are within its megabyte, though the text
    /// made of them is three times that. The pong after it says no close came first.
    @Test func theAttachRouteMeasuresATextFrameInBytes() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try UnreadingWebSocketClient(
            port: fixture.port,
            pathAndQuery: "/attach?token=\(fixture.token.value)&session=gt:none&protocol=\(StreamProtocol.version)")
        let after = await Task.detached { () -> UInt8? in
            client.send(frame: UnreadingWebSocketClient.frame([UInt8](repeating: 0xFF, count: 400 << 10)))
            client.send(frame: UnreadingWebSocketClient.frame(opcode: UnreadingWebSocketClient.ping, [7]))
            // Whatever the stream had for this viewer comes first, as data frames.
            for _ in 0..<8 {
                guard let frame = client.readFrame() else { return nil }
                if frame.opcode != UnreadingWebSocketClient.text, frame.opcode != 0x2 { return frame.opcode }
            }
            return nil
        }.value
        #expect(after == UnreadingWebSocketClient.pong)
    }

    // MARK: A client from before the channel, and a server with no channel

    /// With no `protocol` in the query the socket is closed, and the close frame is
    /// the first frame the client reads: no message comes before it, and no session
    /// is made that could send one later. The close does not wait for the grace,
    /// which is a minute here.
    @Test func aClientWithNoProtocolIsClosedWithNoMessage() async throws {
        let fixture = try await RemoteControlFixture(closeGrace: .seconds(60))
        defer { fixture.shutDown() }
        let client = try UnreadingWebSocketClient(port: fixture.port,
                                                  pathAndQuery: "/control?token=\(fixture.token.value)")
        let first = await Task.detached { client.readFrame()?.opcode }.value
        #expect(first == UnreadingWebSocketClient.closeFrame)
        #expect(fixture.sessionsMade == 0)
        #expect(fixture.source.subscriberCount == 0)
    }

    /// The same through `URLSession`, which is what such a client is built on: its
    /// first receive fails, and the close it was sent is an ordinary one.
    @Test func aClientWithNoProtocolSeesAnOrdinaryClose() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = ControlWebSocketClient(url: fixture.controlURL(""))
        defer { client.close() }
        #expect(await client.closeCode() == .normalClosure)
        #expect(fixture.sessionsMade == 0)
    }

    /// The routes of the protocol before the channel are not there: each is answered
    /// as any path the server does not have, with a good token, a wrong one and
    /// none, and nothing is done. Not one question to the service, and no request
    /// to show a terminal, which is all an activate of a live row would have done.
    @Test(arguments: [["GET", "api/workspaces"], ["POST", "api/workspaces/W/terminal"],
                      ["POST", "api/workspaces/W/claude"], ["POST", "api/terminals/T/activate"],
                      ["POST", "api/sessions/S/restart"], ["POST", "api/sessions/S/stop"],
                      ["POST", "api/sessions/S/close"]])
    func aRouteFromBeforeTheChannelIsNotFound(route: [String]) async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let workspace = fixture.store.projects[0]
        let row = try await fixture.store.openSessionThrowing(for: workspace, kind: .terminal)
        let path = route[1].replacingOccurrences(of: "W", with: workspace.id.uuidString)
            .replacingOccurrences(of: "T", with: row.id.uuidString)
            .replacingOccurrences(of: "S", with: row.sessionId)
        let fake = fixture.fake
        let before = [fake.openCalls.count, fake.stopCalls.count, fake.closeCalls.count, fake.focusCalls.count]
        var shown: [String] = []
        fixture.store.events.subscribe { event in
            if case let .showTerminal(session) = event { shown.append(session) }
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        func status(_ method: String, _ path: String, token: String?) async throws -> Int? {
            let query = token.map { "?token=\($0)" } ?? ""
            var request = URLRequest(url: try #require(
                URL(string: "http://127.0.0.1:\(fixture.port)/\(path)\(query)")))
            request.httpMethod = method
            request.timeoutInterval = 10
            return (try await session.data(for: request).1 as? HTTPURLResponse)?.statusCode
        }

        // The token never reaches a failure line: the code is read first, and the
        // comment names which of the three it was.
        for (name, token) in [("the token", fixture.token.value), ("a wrong token", "not-the-token"), ("no token", nil)] {
            let code = try await status(route[0], path, token: token)
            #expect(code == 404, "with \(name)")
        }
        // The control: a route that is there still tells a wrong token.
        #expect(try await status("GET", "api/sessions", token: "not-the-token") == 401)
        let served = try await status("GET", "api/sessions", token: fixture.token.value)
        #expect(served == 200)

        #expect(fixture.store.projects[0].terminals.map(\.sessionId) == [row.sessionId])
        #expect([fake.openCalls.count, fake.stopCalls.count, fake.closeCalls.count, fake.focusCalls.count] == before)
        #expect(shown.isEmpty)
    }

    @Test func aWrongTokenIsRefusedAtTheUpgrade() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        for token in ["not-the-token", ""] {
            let client = ControlWebSocketClient(url: fixture.controlURL(token: token))
            defer { client.close() }
            #expect(await client.ends())
        }
        #expect(fixture.sessionsMade == 0)
    }

    /// What a refused upgrade is on the wire: 400, for a wrong token on either
    /// socket route and for a server with no channel. Not 401, so a client cannot
    /// read a wrong token off it, which is what `GET /api/hello` is for.
    @Test func aRefusedUpgradeAnswersBadRequest() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let bare = try await RemoteControlFixture(served: false)
        defer { bare.shutDown() }
        let statuses = try await Task.detached { [port = fixture.port, barePort = bare.port, token = bare.token.value] in
            [try UnreadingWebSocketClient(port: port, pathAndQuery: "/control?token=wrong&protocol=1",
                                          upgraded: false).status,
             try UnreadingWebSocketClient(port: port, pathAndQuery: "/control?token=wrong", upgraded: false).status,
             try UnreadingWebSocketClient(port: port, pathAndQuery: "/attach?token=wrong&session=gt:1&protocol=2",
                                          upgraded: false).status,
             try UnreadingWebSocketClient(port: barePort, pathAndQuery: "/control?token=\(token)&protocol=1",
                                          upgraded: false).status]
        }.value
        #expect(statuses == [400, 400, 400, 400])
    }

    /// A server made with no control channel refuses the upgrade, good token or not,
    /// and whether or not the query names a `protocol`.
    @Test(arguments: ["&protocol=1", ""])
    func aServerWithNoChannelRefusesTheUpgrade(query: String) async throws {
        let fixture = try await RemoteControlFixture(served: false)
        defer { fixture.shutDown() }
        let client = ControlWebSocketClient(url: fixture.controlURL(query))
        defer { client.close() }
        #expect(await client.ends())
        #expect(fixture.sessionsMade == 0)
        let status = try await Task.detached { [port = fixture.port, token = fixture.token.value] in
            try UnreadingWebSocketClient(port: port, pathAndQuery: "/control?token=\(token)\(query)",
                                         upgraded: false).status
        }.value
        #expect(status == 400)
    }

    // MARK: GET /api/hello

    @Test func helloAnswersTheVersionToAGoodTokenAndRefusesAnyOther() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }

        let good = try await get("api/hello", port: fixture.port, token: fixture.token.value)
        #expect(good.status == 200)
        #expect(good.body == #"{"protocol":1}"#)
        #expect(try await get("api/hello", port: fixture.port, token: "not-the-token").status == 401)
        #expect(try await get("api/hello", port: fixture.port, token: "").status == 401)
        #expect(try await get("api/hello", port: fixture.port, token: nil).status == 401)
    }

    /// 404 is what a client reads as a server from before the channel. The token
    /// is still checked first.
    @Test func helloOfAServerWithNoChannelIsNotFound() async throws {
        let fixture = try await RemoteControlFixture(served: false)
        defer { fixture.shutDown() }
        let hello = try await get("api/hello", port: fixture.port, token: fixture.token.value).status
        #expect(hello == 404)
        #expect(try await get("api/hello", port: fixture.port, token: "not-the-token").status == 401)
    }

    // MARK: A client that does not read

    /// The part is larger than the socket and the channel hold, so the write of it
    /// stops when the client does not read. The deadline is 0.3 seconds here.
    @Test func aClientThatStopsReadingIsDroppedAndAnotherIsStillServed() async throws {
        let fixture = try await RemoteControlFixture(rows: 6, writeDeadline: .milliseconds(300))
        defer { fixture.shutDown() }
        let part = try #require(fixture.source.parts()[ControlPart.workspaces])
        #expect(part.count > 1 << 20)

        let stopped = try UnreadingWebSocketClient(port: fixture.port,
                                                   pathAndQuery: "/control?token=\(fixture.token.value)&protocol=1")
        stopped.send([hello])
        // The other one reads the same part whole, and is answered meanwhile.
        let reading = try await connected(to: fixture)
        defer { reading.close() }
        try await reading.send(stopOfNothing(id: 1))
        #expect(try await reading.next() == answerToNothing(id: 1))

        await controlUntil("the stopped client being dropped") {
            fixture.sessionsMade == 2 && fixture.sessionsEnded == 1 && fixture.connectionCount == 1
                && fixture.source.subscriberCount == 1
        }
        // It got less than the part, and then the end.
        let end = await Task.detached { stopped.readToEnd() }.value
        #expect(end.ended)
        #expect(end.bytes < part.count)

        try await reading.send(stopOfNothing(id: 2))
        #expect(try await reading.next() == answerToNothing(id: 2))
    }

    /// The same client is sent the one part and nothing after it, and nobody else
    /// is connected: the deadline runs for the part's own frames, and needs no later
    /// write to notice.
    @Test func aClientThatReadsNothingOfItsOnePartIsDroppedAtTheDeadline() async throws {
        let fixture = try await RemoteControlFixture(rows: 6, writeDeadline: .milliseconds(300))
        defer { fixture.shutDown() }
        let part = try #require(fixture.source.parts()[ControlPart.workspaces])
        let stopped = try UnreadingWebSocketClient(port: fixture.port,
                                                   pathAndQuery: "/control?token=\(fixture.token.value)&protocol=1")
        stopped.send([hello])

        await controlUntil("the client being dropped") { fixture.sessionsMade == 1 && fixture.everySessionEnded }
        let end = await Task.detached { stopped.readToEnd() }.value
        #expect(end.ended)
        #expect(end.bytes < part.count)
    }

    /// Answers nobody reads pile up behind a part that is not read, and the count
    /// of them ends the connection. The deadline is out of reach here, so only the
    /// count can.
    @Test func aClientThatAsksAndReadsNothingIsDroppedAtTheLimit() async throws {
        let fixture = try await RemoteControlFixture(rows: 6, writeDeadline: .seconds(120), maxMessagesWaiting: 32)
        defer { fixture.shutDown() }
        let stopped = try UnreadingWebSocketClient(port: fixture.port,
                                                   pathAndQuery: "/control?token=\(fixture.token.value)&protocol=1")
        stopped.send([hello])
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }
        stopped.send((1...100).map(stopOfNothing(id:)))

        await controlUntil("the connection ending") { fixture.sessionsMade == 1 && fixture.everySessionEnded }
        let end = await Task.detached { stopped.readToEnd() }.value
        #expect(end.ended)
    }

    /// With the same small limit, a client that reads each answer keeps its
    /// connection however many it asks for.
    @Test func aClientThatReadsItsAnswersIsNotDroppedAtTheLimit() async throws {
        let fixture = try await RemoteControlFixture(maxMessagesWaiting: 32)
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        defer { client.close() }
        for id in 1...300 {
            try await client.send(stopOfNothing(id: id))
            #expect(try await client.next() == answerToNothing(id: id))
        }
        #expect(fixture.sessionsEnded == 0)
    }

    // MARK: The end of a connection

    @Test func aPeerThatClosesEndsItsSession() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let client = try await connected(to: fixture)
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }

        client.close()
        await controlUntil("the session ending") { fixture.sessionsEnded == 1 && fixture.everySessionEnded }
        #expect(fixture.sessionsMade == 1)
    }

    /// The reading loop is not parked in the handler, so it sees the peer go.
    @Test func aPeerThatClosesWhileAHandlerRunsEndsItsSession() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let gate = ControlOpenGate()
        fixture.fake.openGate = { await gate.passThrough() }
        let client = try await connected(to: fixture)
        try await client.send(.request(id: 1, method: ControlMethod.terminalOpen, params: fixture.openRequestParams))
        await controlUntil("the handler being entered") { gate.entered == 1 }

        client.close()
        // With the handler still held.
        await controlUntil("the session ending") { fixture.sessionsEnded == 1 && fixture.everySessionEnded }
        #expect(gate.entered == 1)
        gate.release()
        #expect(fixture.sessionsMade == 1)
    }

    /// More requests waiting than the session holds: it closes, and the route
    /// sends the close frame.
    @Test func tooManyRequestsWaitingEndTheConnection() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let gate = ControlOpenGate()
        fixture.fake.openGate = { await gate.passThrough() }
        let client = try await connected(to: fixture)
        defer { client.close() }
        try await client.send(.request(id: 1, method: ControlMethod.terminalOpen, params: fixture.openRequestParams))
        await controlUntil("the handler being entered") { gate.entered == 1 }

        for id in 2...(ControlSession.maxWaitingRequests + 2) {
            client.task.send(.string(ControlCodec.text(for: stopOfNothing(id: id)))) { _ in }
        }
        #expect(await client.closeCode() == .normalClosure)
        await controlUntil("the session ending") { fixture.everySessionEnded }
        gate.release()
    }

    /// Every session is ended by the time `stop()` returns, also one that never
    /// said `hello`, and each client sees the end.
    @Test func stopEndsEverySession() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let one = try await connected(to: fixture)
        let two = try await connected(to: fixture)
        let silent = ControlWebSocketClient(url: fixture.controlURL())
        defer { one.close(); two.close(); silent.close() }
        await controlUntil("three sessions") {
            fixture.sessionsMade == 3 && fixture.source.subscriberCount == 2
        }

        fixture.stopServer()
        #expect(fixture.sessionsEnded == 3)
        #expect(fixture.everySessionEnded)
        #expect(await one.ends())
        #expect(await two.ends())
        #expect(await silent.ends())
        // The handlers return after the stop and end nothing a second time.
        await controlUntil("the handlers returning") { fixture.server.controlConnections.handlersReturned == 3 }
        #expect(fixture.sessionsEnded == 3)
    }

    @Test func theDefaultsAreTheLocalServers() async throws {
        let fixture = try await RemoteControlFixture()
        defer { fixture.shutDown() }
        let channel = RemoteControlChannel(source: fixture.source, dispatcher: fixture.dispatcher)
        #expect(channel.maxMessagesWaiting == LocalControlServer.maxMessagesWaiting)
        #expect(channel.writeDeadline == .seconds(5))
        #expect(channel.version == ControlProtocol.version)
    }
}
