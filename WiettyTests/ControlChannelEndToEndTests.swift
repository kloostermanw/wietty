import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// Which carrier a test runs the control channel over.
enum ControlTransport: String, CaseIterable, Sendable {
    /// `WS /control` of a real `RemoteServer` on 127.0.0.1, through the package's
    /// `WebSocketControlLink` and its probe of `GET /api/hello`.
    case webSocket
    /// The Unix socket of a real `LocalControlServer`, through `LocalControlLink`.
    case unixSocket
}

/// A serving side with one workspace, and the package's `WorkspaceStore`s made
/// against it over one transport.
@MainActor
private final class ChannelWorld {
    let transport: ControlTransport
    let remote: RemoteControlFixture?
    let local: ControlServerFixture?
    private var stores: [WorkspaceStore] = []

    init(_ transport: ControlTransport, version: Int = ControlProtocol.version, served: Bool = true) async throws {
        self.transport = transport
        switch transport {
        case .webSocket:
            remote = try await RemoteControlFixture(version: version, served: served)
            local = nil
        case .unixSocket:
            remote = nil
            local = try ControlServerFixture()
        }
    }

    var projects: ProjectStore { remote?.store ?? local!.store }
    var fake: FakeTerminalService { remote?.fake ?? local!.fake }
    var source: ControlStateSource { remote?.source ?? local!.source }

    /// What the serving side would send now.
    var served: [Workspace] { ControlStateEncoder.workspaces(from: projects) }

    /// A started store. Over the WebSocket it is the package's own for a
    /// connection, with its real link, its real probe and its real delays. Over the
    /// Unix socket it has no probe, as the app's local store has none.
    func makeStore(token: String? = nil) -> WorkspaceStore {
        let store: WorkspaceStore
        if let remote {
            var connection = remote.connection
            if let token { connection.token = token }
            store = WorkspaceStore(connection: connection)
        } else {
            let path = local!.path
            store = WorkspaceStore(makeLink: { LocalControlLink(path: path) },
                                   requestTimeout: .seconds(10), retryDelay: .milliseconds(50))
        }
        stores.append(store)
        store.start()
        return store
    }

    func stopServer() {
        remote?.stopServer()
        local?.server.stop()
    }

    func startServerAgain() async throws {
        try await remote?.startServerAgain()
        try local?.server.start()
    }

    func shutDown() {
        stores.forEach { $0.stop() }
        remote?.shutDown()
        local?.server.stop()
    }
}

/// The package's real `WorkspaceStore` against the real servers of the control
/// channel, over both transports: the proof from end to end that the client and
/// the server agree, which neither side's own tests can give.
///
/// Every wait is bounded by `controlUntil` (ten seconds), and an action by the
/// store's own request timeout. The WebSocket stores are the package's for a
/// connection, so their retry after a drop is the real two seconds.
@Suite @MainActor struct ControlChannelEndToEndTests {
    private func row(_ id: UUID, in store: WorkspaceStore) -> TerminalRow? {
        store.workspaces.lazy.flatMap(\.terminals).first { $0.id == id }
    }

    private func connected(_ world: ChannelWorld,
                           sourceLocation: SourceLocation = #_sourceLocation) async -> WorkspaceStore {
        let store = world.makeStore()
        await controlUntil("the store connecting", sourceLocation: sourceLocation) { store.state == .connected }
        return store
    }

    // MARK: Both transports

    @Test(arguments: ControlTransport.allCases)
    func theStoreConnectsWithTheServersWorkspaces(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        world.projects.addTerminalRow(slot: "declared", for: world.projects.projects[0].id)
        _ = try await world.projects.openSessionThrowing(for: world.projects.projects[0], kind: .terminal)

        let store = world.makeStore()
        #expect(store.state == .connecting)
        await controlUntil("the store connecting") { store.state == .connected }

        #expect(store.workspaces == world.served)
        #expect(store.workspaces.map(\.name) == ["proj"])
        #expect(store.workspaces[0].terminals.map(\.session) == ["", "sess-1"])
    }

    /// Open, activate, restart, stop and close, each through one store, each seen
    /// by a second one, and each already in the acting store's `workspaces` when
    /// the action returns.
    @Test(arguments: ControlTransport.allCases)
    func everyActionShowsInTheActingStoreAtOnceAndInASecondStore(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let acting = await connected(world)
        let watching = await connected(world)
        let workspace = try #require(acting.workspaces.first?.id)

        // Open.
        let opened = try await acting.openTerminal(in: workspace, kind: "terminal")
        #expect(!opened.session.isEmpty)
        #expect(row(opened.terminal, in: acting)?.session == opened.session)
        #expect(acting.workspaces == world.served)
        await controlUntil("the second store seeing the open") {
            row(opened.terminal, in: watching)?.session == opened.session
        }

        // Activate, of a row that has no session yet.
        world.projects.addTerminalRow(slot: "spare", for: workspace)
        let idle = try #require(world.projects.projects[0].terminals.last?.id)
        await controlUntil("both stores seeing the declared row") {
            row(idle, in: acting)?.session == "" && row(idle, in: watching)?.session == ""
        }
        let started = try await acting.activate(terminal: idle)
        #expect(!started.isEmpty)
        #expect(row(idle, in: acting)?.session == started)
        await controlUntil("the second store seeing the activate") { row(idle, in: watching)?.session == started }

        // Restart.
        let restarted = try await acting.restart(terminal: opened.terminal)
        #expect(restarted != opened.session)
        #expect(row(opened.terminal, in: acting)?.session == restarted)
        await controlUntil("the second store seeing the restart") {
            row(opened.terminal, in: watching)?.session == restarted
        }

        // Stop. What a stop changes at once is the row's bell, so it rings first.
        world.projects.handle(.bell(sessionId: restarted))
        await controlUntil("both stores seeing the bell") {
            row(opened.terminal, in: acting)?.needsAttention == true
                && row(opened.terminal, in: watching)?.needsAttention == true
        }
        try await acting.stop(terminal: opened.terminal)
        #expect(world.fake.stopCalls == [restarted])
        #expect(row(opened.terminal, in: acting)?.needsAttention == false)
        await controlUntil("the second store seeing the stop") {
            row(opened.terminal, in: watching)?.needsAttention == false
        }
        // The row's end is the monitor's to tell, after the answer. The fake
        // service has no monitor, so the test tells the store what one would.
        world.projects.handle(.terminated(sessionId: restarted))
        await controlUntil("both stores seeing the row exited") {
            row(opened.terminal, in: acting)?.exited == true && row(opened.terminal, in: watching)?.exited == true
        }

        // Close.
        try await acting.close(terminal: opened.terminal)
        #expect(row(opened.terminal, in: acting) == nil)
        #expect(acting.workspaces == world.served)
        await controlUntil("the second store seeing the close") { row(opened.terminal, in: watching) == nil }

        // And the one request that names no row.
        try await acting.refreshGit()
        #expect(watching.workspaces == world.served)
    }

    @Test(arguments: ControlTransport.allCases)
    func aFailingActionThrowsTheServersWordsAndCode(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let store = await connected(world)
        let workspace = try #require(store.workspaces.first?.id)

        world.fake.openErrorToThrow = .failed("no pty left")
        await #expect(throws: ControlError(code: "failed", message: "no pty left")) {
            _ = try await store.openTerminal(in: workspace, kind: "terminal")
        }
        world.fake.openErrorToThrow = nil
        await #expect(throws: ControlError(code: "not-found", message: "No terminal has that id.")) {
            _ = try await store.activate(terminal: UUID())
        }
        await #expect(throws: ControlError(code: "not-found", message: "No workspace has that id.")) {
            _ = try await store.openTerminal(in: UUID(), kind: "terminal")
        }
        do {
            _ = try await store.openTerminal(in: workspace, kind: "browser")
            Issue.record("a kind this Mac cannot open was opened")
        } catch let error as ControlError {
            #expect(error.code == "invalid")
        }
        // The failure went to the client that asked, not into the serving Mac's alert.
        #expect(world.projects.lastError == nil)
        #expect(store.state == .connected)
        #expect(store.workspaces == world.served)
    }

    /// The server stops: the store keeps what it had and says unreachable. The
    /// server returns: the store connects again and has what changed meanwhile.
    @Test(arguments: ControlTransport.allCases)
    func theServerStoppingAndReturning(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let store = await connected(world)
        let before = store.workspaces

        world.stopServer()
        await controlUntil("the store saying unreachable") { store.state == .unreachable }
        #expect(store.workspaces == before)
        #expect(world.source.subscriberCount == 0)
        do {
            try await store.refreshGit()
            Issue.record("a request was answered with the server stopped")
        } catch let error as ControlError {
            #expect(error.code == "connection-lost")
        }

        world.projects.addTerminalRow(slot: "while-away", for: world.projects.projects[0].id)
        try await world.startServerAgain()
        await controlUntil("the store connecting again") { store.state == .connected }
        #expect(store.workspaces == world.served)
        #expect(store.workspaces != before)
        let opened = try await store.openTerminal(in: store.workspaces[0].id, kind: "terminal")
        #expect(row(opened.terminal, in: store)?.session == opened.session)
    }

    /// A store that is stopped ends its session on the server.
    @Test(arguments: ControlTransport.allCases)
    func aStoppedStoreLeavesNoSession(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let store = await connected(world)
        await controlUntil("the session subscribing") { world.source.subscriberCount == 1 }

        store.stop()
        await controlUntil("the session ending") { world.source.subscriberCount == 0 }
        if let remote = world.remote {
            await controlUntil("the connection ending") { remote.sessionsMade == 1 && remote.everySessionEnded }
        }
    }

    // MARK: The WebSocket

    @Test func aWrongTokenIsUnauthorized() async throws {
        let world = try await ChannelWorld(.webSocket)
        defer { world.shutDown() }
        let store = world.makeStore(token: "not-the-token")
        await controlUntil("the store saying unauthorized") { store.state == .unauthorized }
        #expect(store.workspaces.isEmpty)
        #expect(world.remote?.sessionsMade == 0)
    }

    /// The server is one of another version: here one that says 2, which the
    /// package's store of version 1 asks for version 1 in its URL. The server's
    /// `hello` reaches the store before the socket ends, so the store names both.
    @Test func aServerOfAnotherVersionIsIncompatibleWithBothNumbers() async throws {
        let world = try await ChannelWorld(.webSocket, version: ControlProtocol.version + 1)
        defer { world.shutDown() }
        let store = world.makeStore()
        await controlUntil("the store saying incompatible") {
            store.state == .incompatible(server: ControlProtocol.version + 1, client: ControlProtocol.version)
        }
        #expect(world.remote?.sessionsMade == 0)
    }

    /// A server with no control channel is one from before it: the upgrade is
    /// refused and the probe answers 404.
    @Test func aServerWithNoChannelIsIncompatibleWithVersionZero() async throws {
        let world = try await ChannelWorld(.webSocket, served: false)
        defer { world.shutDown() }
        let store = world.makeStore()
        await controlUntil("the store saying incompatible") {
            store.state == .incompatible(server: 0, client: ControlProtocol.version)
        }
    }

    // MARK: The Unix socket link

    /// The events of a link, collected for a test to wait on.
    @MainActor
    private final class Events {
        var seen: [ControlLinkEvent] = []
        var finished = false

        init(of link: any ControlLink) {
            let events = link.events
            Task { @MainActor [self] in
                for await event in events { seen.append(event) }
                finished = true
            }
        }
    }

    @Test func aLinkToNoSocketClosesOnce() async throws {
        let link = LocalControlLink(path: NSTemporaryDirectory() + "none-\(UUID().uuidString.prefix(8)).sock")
        let events = Events(of: link)
        link.start()
        link.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen == [.closed])
        link.stop()
        #expect(events.seen == [.closed])
    }

    @Test func aLinkStoppedBeforeItStartedClosesOnce() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        let link = LocalControlLink(path: fixture.path)
        let events = Events(of: link)
        link.stop()
        link.stop()
        link.start()
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen == [.closed])
        #expect(fixture.server.sessionsMade == 0)
    }

    /// A message above the limit is not sent and costs the link nothing, a message
    /// sent right after `start()` is not lost, and `stop()` makes the one `.closed`.
    @Test func aLinkSendsInOrderDropsWhatIsTooLargeAndClosesOnce() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        let link = LocalControlLink(path: fixture.path)
        let events = Events(of: link)
        let hello = ControlMessage.hello(protocolVersion: ControlProtocol.version)
        let state = try #require(fixture.workspaces)

        link.start()
        link.send(hello)
        await controlUntil("the handshake") { events.seen == [.message(hello), .message(state)] }

        let tooLarge = Data(#"{"x":""#.utf8)
            + Data(repeating: UInt8(ascii: "x"), count: ControlProtocol.maxMessageSize) + Data(#""}"#.utf8)
        link.send(.request(id: 1, method: ControlMethod.gitRefresh, params: tooLarge))
        link.send(.request(id: 2, method: ControlMethod.gitRefresh, params: ControlJSON.emptyObject))
        let answer = ControlMessage.response(id: 2, outcome: .success(ControlJSON.emptyObject))
        await controlUntil("the answer") { events.seen.last == .message(answer) }
        #expect(events.seen == [.message(hello), .message(state), .message(answer)])

        link.stop()
        link.stop()
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen == [.message(hello), .message(state), .message(answer), .closed])
        await controlUntil("the session ending") { fixture.everySessionEnded }
    }

    /// The server stopping reaches the link as its one `.closed`.
    @Test func aLinkWhoseServerStopsClosesOnce() async throws {
        let fixture = try ControlServerFixture()
        let link = LocalControlLink(path: fixture.path)
        let events = Events(of: link)
        link.start()
        link.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the handshake") { events.seen.count == 2 }

        fixture.server.stop()
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen.last == .closed)
        #expect(events.seen.filter { $0 == .closed }.count == 1)
    }

    /// A link nobody holds any more ends its connection.
    @Test func aReleasedLinkEndsItsConnection() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        var link: LocalControlLink? = LocalControlLink(path: fixture.path)
        link?.start()
        link?.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }

        link = nil
        await controlUntil("the session ending") { fixture.everySessionEnded && fixture.server.connectionCount == 0 }
    }
}
