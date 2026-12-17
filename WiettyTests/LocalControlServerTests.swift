import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// A raw client of the control channel's Unix socket: plain `socket`, `connect`,
/// `read` and `write`, every wait bounded, so a fault fails a test and never hangs
/// the host.
final class ControlSocketClient: @unchecked Sendable {
    let fd: Int32
    private var buffer: [UInt8] = []
    private var open = true

    init(path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var suppress: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppress, socklen_t(MemoryLayout<Int32>.size))
        // A server that stopped reading fails a send instead of holding the test.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw LocalSocketError.socketFailed(code)
        }
    }

    deinit { close() }

    func close() {
        guard open else { return }
        open = false
        Darwin.close(fd)
    }

    @discardableResult
    func sendRaw(_ bytes: [UInt8]) -> Bool {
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

    /// A frame with whatever length, type byte and body the test wants.
    static func frame(type: UInt8 = 0x01, _ body: [UInt8], length: Int? = nil) -> [UInt8] {
        let length = UInt32(length ?? body.count + 1)
        return [UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF),
                UInt8(length & 0xFF), type] + body
    }

    @discardableResult
    func send(_ message: ControlMessage) -> Bool {
        guard let frame = try? ControlCodec.socketFrame(for: message) else { return false }
        return sendRaw(frame)
    }

    @discardableResult
    func sendJSON(_ text: String) -> Bool {
        sendRaw(Self.frame(Array(text.utf8)))
    }

    /// Up to 64 KiB more, within `seconds`. Nil at the end of the connection, zero
    /// when nothing came in time.
    private func readMore(until deadline: Date) -> Int? {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return 0 }
            var readable = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&readable, 1, Int32(max(1, min(remaining, 0.2) * 1000))) > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            buffer += chunk[0..<count]
            return count
        }
    }

    /// The next message, or nil when the socket ends, nothing comes in time, or a
    /// frame is no message.
    func next(within seconds: Double = 10) -> ControlMessage? {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if buffer.count >= 4 {
                let length = buffer[0..<4].reduce(0) { $0 << 8 | Int($1) }
                if length >= 1, buffer.count >= 4 + length {
                    let payload = Array(buffer[5..<(4 + length)])
                    let type = buffer[4]
                    buffer.removeFirst(4 + length)
                    guard type == 0x01 else { return nil }
                    return ControlCodec.message(fromSocketPayload: payload)
                }
            }
            guard let got = readMore(until: deadline), got > 0 else { return nil }
        }
    }

    /// The next `workspaces` part: a session writes its parts in sorted name order,
    /// so the `agents`, `config`, `groups`, `jobs`, `notices` and `settings` parts come first and are skipped here.
    func nextWorkspaces(within seconds: Double = 10) -> ControlMessage? {
        let message = next(within: seconds)
        if case .state(ControlPart.agents, _)? = message { return nextWorkspaces(within: seconds) }
        if case .state(ControlPart.config, _)? = message { return nextWorkspaces(within: seconds) }
        if case .state(ControlPart.groups, _)? = message { return nextWorkspaces(within: seconds) }
        if case .state(ControlPart.jobs, _)? = message { return nextWorkspaces(within: seconds) }
        if case .state(ControlPart.notices, _)? = message { return nextWorkspaces(within: seconds) }
        if case .state(ControlPart.settings, _)? = message { return nextWorkspaces(within: seconds) }
        return message
    }

    /// Whether the server ended the connection within `seconds`, and how many bytes
    /// came before it did (what was buffered already included).
    func readToEnd(within seconds: Double = 10) -> (ended: Bool, bytes: Int) {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            guard let got = readMore(until: deadline) else { return (true, buffer.count) }
            if got == 0 { return (false, buffer.count) }
        }
    }

    /// Whether the server closed the socket with nothing more sent.
    func endsWithNothing(within seconds: Double = 10) -> Bool {
        let end = readToEnd(within: seconds)
        return end.ended && end.bytes == 0
    }
}

/// Holds an open of the fake service until the test lets go.
@MainActor
final class ControlOpenGate {
    private(set) var entered = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func passThrough() async {
        entered += 1
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// A store with one workspace, and a server on a socket of its own.
@MainActor
final class ControlServerFixture {
    let store: ProjectStore
    let fake = FakeTerminalService()
    let source: ControlStateSource
    let dispatcher: ControlDispatcher
    /// Made when `events` is asked for, and handed to the server.
    let events: ControlEventHub?
    let server: LocalControlServer
    let path: String
    private let suite = "test.\(UUID().uuidString)"

    /// The store's defaults are a suite of this fixture's own, emptied with it, so
    /// no run leaves a setting in `~/Library/Preferences` (an empty file stays).
    deinit {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// - Parameter rows: declared rows with long labels, to make the `workspaces`
    ///   part larger than a socket's buffers.
    init(writeDeadline: TimeInterval = 5, rows: Int = 0,
         maxConnections: Int = LocalControlServer.maxConnections,
         maxMessagesWaiting: Int = LocalControlServer.maxMessagesWaiting,
         gitProvider: GitInfoProviding = FakeGitInfoProvider(), events withEvents: Bool = false,
         launcher: FakeProcessLauncher? = nil) throws {
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let launcher {
            store = ProjectStore(defaults: UserDefaults(suiteName: suite)!,
                                 service: fake, gitProvider: gitProvider,
                                 processSupervisor: ProcessSupervisor(launcher: launcher),
                                 testSupervisor: TestSupervisor(launcher: launcher),
                                 checkSupervisor: CheckSupervisor(launcher: launcher))
        } else {
            store = ProjectStore(defaults: UserDefaults(suiteName: suite)!,
                                 service: fake, gitProvider: gitProvider)
        }
        try store.addProject(url: folder)
        // The workspace's own name carries the bytes: it is in the `workspaces` part and in no other,
        // where a row's slot is in the `config` part too (and a terminal row's rename sets its slot).
        if rows > 0 {
            store.renameWorkspace(store.projects[0], to: String(repeating: "r", count: 2000 * rows))
        }
        source = ControlStateSource(store: store)
        try PaddedStateCheck.verify(source, padded: rows > 0)
        dispatcher = ControlDispatcher(store: store)
        events = withEvents ? ControlEventHub(store: store) : nil
        // Short: `sun_path` is 104 bytes, and the temp directory spends about half.
        path = NSTemporaryDirectory() + "lcs-\(UUID().uuidString.prefix(8)).sock"
        server = LocalControlServer(path: path, source: source, dispatcher: dispatcher,
                                    events: events, writeDeadline: writeDeadline, maxConnections: maxConnections,
                                    maxMessagesWaiting: maxMessagesWaiting)
        try server.start()
    }

    var agents: ControlMessage? {
        source.parts()[ControlPart.agents].map { .state(part: ControlPart.agents, value: $0) }
    }

    var config: ControlMessage? {
        source.parts()[ControlPart.config].map { .state(part: ControlPart.config, value: $0) }
    }

    var jobs: ControlMessage? {
        source.parts()[ControlPart.jobs].map { .state(part: ControlPart.jobs, value: $0) }
    }

    var notices: ControlMessage? {
        source.parts()[ControlPart.notices].map { .state(part: ControlPart.notices, value: $0) }
    }

    var settings: ControlMessage? {
        source.parts()[ControlPart.settings].map { .state(part: ControlPart.settings, value: $0) }
    }

    var groups: ControlMessage? {
        source.parts()[ControlPart.groups].map { .state(part: ControlPart.groups, value: $0) }
    }

    var workspaces: ControlMessage? {
        source.parts()[ControlPart.workspaces].map { .state(part: ControlPart.workspaces, value: $0) }
    }

    var openRequestParams: Data {
        (try? ControlJSON.encode(TerminalOpenParams(workspace: store.projects[0].id, kind: "terminal"))) ?? Data()
    }

    /// Every session made was ended, and the source has nobody left.
    var everySessionEnded: Bool {
        server.sessionsMade == server.sessionsEnded && source.subscriberCount == 0
    }
}

/// Waits for something on the main actor. The limit only ends a run in which it
/// never comes: it fails the test and proves nothing by passing.
func controlUntil(_ what: String, sourceLocation: SourceLocation = #_sourceLocation,
                  _ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(10)
    while await !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("never came: \(what)", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(2))
    }
}

/// The control channel on its Unix socket, with a real socket in the temporary
/// directory and a raw client. The tests are not on the main actor: a client's
/// bounded waits must not hold the actor the sessions answer on.
@Suite struct LocalControlServerTests {
    private let version = ControlProtocol.version

    private func hello(_ version: Int = ControlProtocol.version) -> ControlMessage {
        .hello(protocolVersion: version)
    }

    /// A request that changes nothing and is answered `not-found`.
    private func stopOfNothing(id: Int) -> ControlMessage {
        .request(id: id, method: ControlMethod.terminalStop,
                 params: (try? ControlJSON.encode(TerminalParams(terminal: UUID()))) ?? Data())
    }

    private func answerToNothing(id: Int) -> ControlMessage {
        .response(id: id, outcome: .failure(ControlError(code: "not-found", message: "No terminal has that id.")))
    }

    /// A client past its handshake: it has read the `hello` and the first state.
    private func connected(to fixture: ControlServerFixture,
                           sourceLocation: SourceLocation = #_sourceLocation) async throws -> ControlSocketClient {
        let client = try ControlSocketClient(path: fixture.path)
        client.send(hello())
        #expect(client.next() == hello(), sourceLocation: sourceLocation)
        let state = await fixture.workspaces
        #expect(client.nextWorkspaces() == state, sourceLocation: sourceLocation)
        return client
    }

    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    // MARK: The socket

    @Test func theSocketFileIsForItsOwnerAlone() async throws {
        let fixture = try await ControlServerFixture()
        var info = stat()
        #expect(lstat(fixture.path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
        #expect(info.st_mode & 0o777 == 0o600)
        await fixture.server.stop()
    }

    // MARK: The handshake

    @Test func aHelloIsAnsweredAndTheWorkspacesFollow() async throws {
        let fixture = try await ControlServerFixture()
        let client = try ControlSocketClient(path: fixture.path)
        client.send(hello())
        #expect(client.next() == hello())
        let state = try #require(await fixture.workspaces)
        #expect(client.nextWorkspaces() == state)
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }
        await fixture.server.stop()
    }

    /// The answer is flushed before the descriptor is closed.
    @Test func anotherVersionIsAnsweredAndThenClosed() async throws {
        let fixture = try await ControlServerFixture()
        let client = try ControlSocketClient(path: fixture.path)
        client.send(hello(version + 1))
        #expect(client.next() == hello())
        #expect(client.endsWithNothing())
        await controlUntil("the session ending") {
            fixture.server.sessionsMade == 1 && fixture.everySessionEnded && fixture.server.connectionCount == 0
        }
        await fixture.server.stop()
    }

    @Test func aRequestBeforeHelloClosesWithNoAnswer() async throws {
        let fixture = try await ControlServerFixture()
        let client = try ControlSocketClient(path: fixture.path)
        client.send(stopOfNothing(id: 1))
        #expect(client.endsWithNothing())
        await controlUntil("the session ending") {
            fixture.server.sessionsMade == 1 && fixture.everySessionEnded
        }
        await fixture.server.stop()
    }

    /// Frames before `hello` reach the session as they are, and it closes on each.
    @Test(arguments: [
        ControlSocketClient.frame(Array("nonsense".utf8)),
        ControlSocketClient.frame(type: 0x02, Array(#"{"type":"hello","protocol":1}"#.utf8)),
        [0, 0, 0, 0],
        [0, 0, 0, 1, 0x01]
    ])
    func aFirstFrameThatIsNoMessageClosesWithNoAnswer(frame: [UInt8]) async throws {
        let fixture = try await ControlServerFixture()
        let client = try ControlSocketClient(path: fixture.path)
        client.sendRaw(frame)
        #expect(client.endsWithNothing())
        await controlUntil("the session ending") {
            fixture.server.sessionsMade == 1 && fixture.everySessionEnded
        }
        await fixture.server.stop()
    }

    // MARK: Requests

    @Test func aRequestIsAnsweredAfterTheStateItProduced() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        let before = await fixture.workspaces
        client.send(.request(id: 7, method: ControlMethod.terminalOpen, params: await fixture.openRequestParams))

        // The row is in the `config` part too, which is written before the `workspaces` part.
        let config = try #require(client.next())
        let first = try #require(client.next())
        let second = try #require(client.next())
        let after = await fixture.workspaces
        #expect(after != before)
        #expect(config == (await fixture.config))
        #expect(first == after)
        guard case let .response(id, .success(result)) = second else {
            Issue.record("the second message was no successful response")
            return
        }
        #expect(id == 7)
        let opened = try ControlJSON.decode(TerminalOpenResult.self, from: result)
        let row = await fixture.store.projects[0].terminals.first
        #expect(opened.terminal == row?.id)
        await fixture.server.stop()
    }

    /// Requests written in one go are answered in the order they were written.
    @Test func requestsAreAnsweredInTheOrderTheyWereSent() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        var bytes: [UInt8] = []
        for id in 1...40 { bytes += try ControlCodec.socketFrame(for: stopOfNothing(id: id)) }
        client.sendRaw(bytes)
        for id in 1...40 { #expect(client.next() == answerToNothing(id: id)) }
        await fixture.server.stop()
    }

    /// A change while the connection is idle is sent, and so is the next one: the
    /// server said `writable()` after each state had left its queue.
    @Test func stateChangesAreSentOneAfterTheOther() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        for slot in ["one", "two", "three"] {
            let state = await MainActor.run { () -> ControlMessage? in
                fixture.store.declareTerminalRow(slot: slot, for: fixture.store.projects[0].id)
                return fixture.workspaces
            }
            #expect(client.nextWorkspaces() == state)
        }
        await fixture.server.stop()
    }

    // MARK: Frames that are no message

    @Test func anUnparsedFrameWithAnIdIsAnsweredInvalid() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        // A request with no method.
        client.sendJSON(#"{"type":"request","id":9}"#)
        guard case let .response(id, .failure(error)) = client.next() else {
            Issue.record("no failure came")
            return
        }
        #expect(id == 9)
        #expect(error.code == "invalid")
        await fixture.server.stop()
    }

    /// Each of these is ignored, and the request behind it is answered.
    @Test(arguments: [
        // No JSON at all, and JSON that is no message and has no id.
        ControlSocketClient.frame(Array("nonsense".utf8)),
        ControlSocketClient.frame(Array(#"{"type":"request"}"#.utf8)),
        // Bytes that are no UTF-8.
        ControlSocketClient.frame([0xFF, 0xFE, 0x80]),
        // A type byte other than 0x01, also with a request in it.
        ControlSocketClient.frame(type: 0x00, Array("hi".utf8)),
        ControlSocketClient.frame(type: 0x02, Array(#"{"type":"request","id":5}"#.utf8)),
        // A length of zero (no type byte) and of one (no JSON).
        [0, 0, 0, 0],
        [0, 0, 0, 1, 0x01]
    ])
    func aFrameThatIsNoMessageIsIgnoredAndTheConnectionStays(frame: [UInt8]) async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        client.sendRaw(frame + (try ControlCodec.socketFrame(for: stopOfNothing(id: 3))))
        #expect(client.next() == answerToNothing(id: 3))
        await fixture.server.stop()
    }

    /// One byte of JSON over the limit: skipped, with a request inside it that must
    /// not be read, and the request behind it answered.
    @Test func anOversizedFrameIsSkippedAndTheConnectionStays() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        let head = Array(#"{"type":"request","id":4,"method":""#.utf8)
        let size = ControlProtocol.maxMessageSize + 1
        let body = head + [UInt8](repeating: UInt8(ascii: "x"), count: size - head.count - 2) + Array(#""}"#.utf8)
        #expect(body.count == size)
        #expect(client.sendRaw(ControlSocketClient.frame(body)))
        client.send(stopOfNothing(id: 5))
        #expect(client.next() == answerToNothing(id: 5))
        await fixture.server.stop()
    }

    /// The largest JSON that is still read: answered by its id.
    @Test func aFrameOfExactlyTheLimitIsRead() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        let head = Array(#"{"type":"request","id":4,"method":""#.utf8)
        let size = ControlProtocol.maxMessageSize
        let body = head + [UInt8](repeating: UInt8(ascii: "x"), count: size - head.count - 2) + Array(#""}"#.utf8)
        #expect(client.sendRaw(ControlSocketClient.frame(body)))
        guard case let .response(id, .failure(error)) = client.next() else {
            Issue.record("no failure came")
            return
        }
        #expect(id == 4)
        #expect(error.code == "unknown-method")
        await fixture.server.stop()
    }

    /// A length nothing of this protocol has: taken for a lost frame boundary.
    @Test func aFrameLargerThanIsSkippedEndsTheConnection() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        client.sendRaw(ControlSocketClient.frame([], length: LocalControlServer.maxSkippedFrame + 1))
        #expect(client.endsWithNothing())
        await controlUntil("the session ending") { fixture.everySessionEnded }
        await fixture.server.stop()
    }

    // MARK: The end of a connection

    @Test func aPeerThatClosesEndsItsSession() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }
        client.close()
        await controlUntil("the session ending") {
            fixture.server.sessionsEnded == 1 && fixture.source.subscriberCount == 0
                && fixture.server.connectionCount == 0
        }
        #expect(await fixture.server.sessionsMade == 1)
        await fixture.server.stop()
    }

    /// The reading thread is not parked in the handler, so it sees the peer go.
    @Test func aPeerThatClosesWhileAHandlerRunsEndsItsSession() async throws {
        let fixture = try await ControlServerFixture()
        let gate = await ControlOpenGate()
        await MainActor.run { fixture.fake.openGate = { await gate.passThrough() } }
        let client = try await connected(to: fixture)
        client.send(.request(id: 1, method: ControlMethod.terminalOpen, params: await fixture.openRequestParams))
        await controlUntil("the handler being entered") { gate.entered == 1 }

        client.close()
        // With the handler still held.
        await controlUntil("the session ending") {
            fixture.server.sessionsEnded == 1 && fixture.source.subscriberCount == 0
                && fixture.server.connectionCount == 0
        }
        #expect(await gate.entered == 1)
        await gate.release()
        await fixture.server.stop()
        #expect(await fixture.server.sessionsMade == 1)
        #expect(await fixture.server.sessionsEnded == 1)
    }

    /// More requests waiting than the session holds: it closes, and the server
    /// drops the connection.
    @Test func tooManyRequestsWaitingEndTheConnection() async throws {
        let fixture = try await ControlServerFixture()
        let gate = await ControlOpenGate()
        await MainActor.run { fixture.fake.openGate = { await gate.passThrough() } }
        let client = try await connected(to: fixture)
        client.send(.request(id: 1, method: ControlMethod.terminalOpen, params: await fixture.openRequestParams))
        await controlUntil("the handler being entered") { gate.entered == 1 }
        var bytes: [UInt8] = []
        let most = await ControlSession.maxWaitingRequests
        for id in 2...(most + 2) {
            bytes += try ControlCodec.socketFrame(for: stopOfNothing(id: id))
        }
        client.sendRaw(bytes)
        #expect(client.endsWithNothing())
        await controlUntil("the session ending") { fixture.everySessionEnded }
        await gate.release()
        await fixture.server.stop()
    }

    /// What was handed to `write` goes out before a close the session asked for,
    /// also when it was still waiting for the client to read. The part is larger
    /// than the socket holds, so its write is under way when the session closes
    /// (too many requests waiting), and the client reads it whole afterwards.
    @Test func aCloseTheSessionAsksForComesAfterWhatWasWritten() async throws {
        // A deadline no wait of this test can reach: the write is held on purpose.
        let fixture = try await ControlServerFixture(writeDeadline: 120, rows: 40)
        let state = try #require(await fixture.workspaces)
        let gate = await ControlOpenGate()
        await MainActor.run { fixture.fake.openGate = { await gate.passThrough() } }
        let client = try ControlSocketClient(path: fixture.path)
        client.send(hello())
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }
        client.send(.request(id: 1, method: ControlMethod.terminalOpen, params: await fixture.openRequestParams))
        await controlUntil("the handler being entered") { gate.entered == 1 }
        var bytes: [UInt8] = []
        let most = await ControlSession.maxWaitingRequests
        for id in 2...(most + 2) { bytes += try ControlCodec.socketFrame(for: stopOfNothing(id: id)) }
        client.sendRaw(bytes)
        // The session has closed: it is the one that unsubscribes.
        await controlUntil("the session closing") { fixture.source.subscriberCount == 0 }

        #expect(client.next() == hello())
        #expect(client.nextWorkspaces() == state)
        #expect(client.endsWithNothing())
        await controlUntil("the session ending") { fixture.everySessionEnded }
        await gate.release()
        await fixture.server.stop()
    }

    /// The part is larger than the socket holds, so the write of it stops when the
    /// client does not read. The deadline is 0.3 seconds here.
    @Test func aClientThatStopsReadingIsDroppedAndAnotherIsStillServed() async throws {
        let fixture = try await ControlServerFixture(writeDeadline: 0.3, rows: 40)
        let part = try #require(await fixture.source.parts()[ControlPart.workspaces])
        #expect(part.count > 64 << 10)

        // Taken first: nothing may stand between a client's reads while the server
        // waits on it with this deadline, least of all a wait for the main actor.
        let state = ControlMessage.state(part: ControlPart.workspaces, value: part)

        let stopped = try ControlSocketClient(path: fixture.path)
        stopped.send(hello())
        // The other one reads the same part whole, and is answered meanwhile.
        let reading = try ControlSocketClient(path: fixture.path)
        reading.send(hello())
        #expect(reading.next() == hello())
        #expect(reading.nextWorkspaces() == state)
        reading.send(stopOfNothing(id: 1))
        #expect(reading.next() == answerToNothing(id: 1))

        await controlUntil("the stopped client being dropped") {
            fixture.server.sessionsEnded == 1 && fixture.server.connectionCount == 1
                && fixture.source.subscriberCount == 1
        }
        // It got less than the part, and then the end.
        let end = stopped.readToEnd()
        #expect(end.ended)
        #expect(end.bytes < part.count)

        reading.send(stopOfNothing(id: 2))
        #expect(reading.next() == answerToNothing(id: 2))
        await fixture.server.stop()
        #expect(await fixture.everySessionEnded)
    }

    /// The flush before such a close is held to the deadline too: a client that
    /// never reads what is in its way is dropped all the same.
    @Test func aCloseTheSessionAsksForDoesNotWaitForAClientThatNeverReads() async throws {
        let fixture = try await ControlServerFixture(writeDeadline: 0.3, rows: 40)
        let client = try ControlSocketClient(path: fixture.path)
        client.send(hello())
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }
        let gate = await ControlOpenGate()
        await MainActor.run { fixture.fake.openGate = { await gate.passThrough() } }
        var bytes = try ControlCodec.socketFrame(
            for: .request(id: 1, method: ControlMethod.terminalOpen, params: await fixture.openRequestParams))
        let most = await ControlSession.maxWaitingRequests
        for id in 2...(most + 2) { bytes += try ControlCodec.socketFrame(for: stopOfNothing(id: id)) }
        client.sendRaw(bytes)

        await controlUntil("the connection ending") {
            fixture.server.sessionsMade == 1 && fixture.everySessionEnded && fixture.server.connectionCount == 0
        }
        await gate.release()
        await fixture.server.stop()
    }

    /// One connection over the cap is closed with nothing sent, and a place that
    /// came free is given out again.
    @Test func aConnectionOverTheCapIsClosed() async throws {
        let fixture = try await ControlServerFixture(maxConnections: 1)
        let first = try await connected(to: fixture)
        let second = try ControlSocketClient(path: fixture.path)
        second.send(hello())
        #expect(second.endsWithNothing())
        #expect(await fixture.server.sessionsMade == 1)

        first.close()
        await controlUntil("the place coming free") { fixture.server.connectionCount == 0 }
        let third = try await connected(to: fixture)
        third.send(stopOfNothing(id: 1))
        #expect(third.next() == answerToNothing(id: 1))
        await fixture.server.stop()
    }

    /// Answers nobody reads pile up in the write queue, and the count of them ends
    /// the connection. The deadline is out of reach here, so only the count can.
    @Test func aClientThatAsksFastAndReadsNothingIsDroppedAtTheLimit() async throws {
        let fixture = try await ControlServerFixture(writeDeadline: 120, maxMessagesWaiting: 32)
        let client = try await connected(to: fixture)
        var bytes: [UInt8] = []
        for id in 1...4000 { bytes += try ControlCodec.socketFrame(for: stopOfNothing(id: id)) }
        // Fails part way once the server has dropped the connection.
        client.sendRaw(bytes)
        await controlUntil("the connection ending") {
            fixture.everySessionEnded && fixture.server.connectionCount == 0
        }
        // Whole answers, fewer than were asked for, and then the end.
        var answered = 0
        while client.next() == answerToNothing(id: answered + 1) { answered += 1 }
        #expect(answered < 4000)
        #expect(client.readToEnd().ended)
        await fixture.server.stop()
    }

    /// With the same small limit, a client that reads each answer keeps its
    /// connection however many it asks for.
    @Test func aClientThatReadsItsAnswersIsNotDroppedAtTheLimit() async throws {
        let fixture = try await ControlServerFixture(maxMessagesWaiting: 32)
        let client = try await connected(to: fixture)
        for id in 1...300 {
            client.send(stopOfNothing(id: id))
            #expect(client.next() == answerToNothing(id: id))
        }
        #expect(await fixture.server.sessionsEnded == 0)
        await fixture.server.stop()
    }

    @Test func theLimitOnWaitingMessagesIsTheOneTheTransportsShare() {
        #expect(LocalControlServer.maxMessagesWaiting == 1024)
    }

    // MARK: Stopping

    @Test func stopEndsEveryConnectionAndANewStartServesAgain() async throws {
        let fixture = try await ControlServerFixture()
        let one = try await connected(to: fixture)
        let two = try await connected(to: fixture)
        // One that never said hello has a session too.
        let silent = try ControlSocketClient(path: fixture.path)
        await controlUntil("three sessions") { fixture.server.sessionsMade == 3 }

        // Every session is ended by the time `stop()` returns.
        let ended = await MainActor.run { () -> Bool in
            fixture.server.stop()
            return fixture.server.sessionsEnded == 3 && fixture.source.subscriberCount == 0
                && !fixture.server.isRunning
        }
        #expect(ended)
        #expect(!isSocket(fixture.path))
        #expect(one.endsWithNothing())
        #expect(two.endsWithNothing())
        #expect(silent.endsWithNothing())
        #expect(throws: LocalSocketError.self) { _ = try ControlSocketClient(path: fixture.path) }
        // A second stop does nothing.
        await fixture.server.stop()

        try await fixture.server.start()
        #expect(isSocket(fixture.path))
        let again = try await connected(to: fixture)
        again.send(stopOfNothing(id: 1))
        #expect(again.next() == answerToNothing(id: 1))
        await fixture.server.stop()
        #expect(await fixture.server.sessionsMade == 4)
        #expect(await fixture.everySessionEnded)
        #expect(!isSocket(fixture.path))
    }

    /// A server that is released without `stop()` leaves no socket and no client.
    @Test func aServerThatIsReleasedEndsItsConnections() async throws {
        var fixture: ControlServerFixture? = try await ControlServerFixture()
        let client = try await connected(to: try #require(fixture))
        let path = try #require(fixture?.path)
        let source = try #require(fixture?.source)
        await controlUntil("the session subscribing") { source.subscriberCount == 1 }

        fixture = nil
        #expect(client.endsWithNothing())
        #expect(!isSocket(path))
        await controlUntil("the session ending") { source.subscriberCount == 0 }
    }

    @Test func aSecondStartWhileRunningDoesNothing() async throws {
        let fixture = try await ControlServerFixture()
        let client = try await connected(to: fixture)
        try await fixture.server.start()
        client.send(stopOfNothing(id: 1))
        #expect(client.next() == answerToNothing(id: 1))
        await fixture.server.stop()
    }
}

/// What the padded fixtures of the control tests hold to: the padding is in the `workspaces` part
/// alone, so the one large part is the one a test names, and the `config` part, which is written
/// before it, stays small.
enum PaddedStateCheck {
    struct Violation: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor
    static func verify(_ source: ControlStateSource, padded: Bool) throws {
        let parts = source.parts()
        let config = parts[ControlPart.config]?.count ?? 0
        let workspaces = parts[ControlPart.workspaces]?.count ?? 0
        guard config < 8 << 10 else { throw Violation(description: "the config part is \(config) bytes") }
        if padded, workspaces < 64 << 10 {
            throw Violation(description: "the workspaces part is only \(workspaces) bytes")
        }
    }
}
