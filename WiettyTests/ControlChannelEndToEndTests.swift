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
            remote = try await RemoteControlFixture(version: version, served: served, events: true)
            local = nil
        case .unixSocket:
            remote = nil
            local = try ControlServerFixture(events: true)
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
        world.projects.declareTerminalRow(slot: "declared", for: world.projects.projects[0].id)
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
        world.projects.declareTerminalRow(slot: "spare", for: workspace)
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
        // It is answered when the refresh has been started, and what the refresh
        // finds arrives as state.
        try await acting.refreshGit()
        await controlUntil("both stores holding what is served") {
            acting.workspaces == world.served && watching.workspaces == world.served
        }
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
        #expect(world.projects.notices.messages.last == nil)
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

        world.projects.declareTerminalRow(slot: "while-away", for: world.projects.projects[0].id)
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

    // MARK: Events, the four methods and the agents

    /// What a store was told by the server's `event` messages, with what the store
    /// held about the row at the moment each was read.
    @MainActor
    private final class EventLog {
        private(set) var events: [ControlEvent] = []
        private(set) var needsAttentionWhenRead: [Bool?] = []
        private(set) var rowHeldWhenRead: [Bool] = []
        private var reader: Task<Void, Never>?

        init(_ store: WorkspaceStore) {
            reader = Task { @MainActor [weak self, store] in
                for await event in store.events {
                    guard let self else { return }
                    let row = store.workspaces.lazy.flatMap(\.terminals).first { $0.id == event.terminal }
                    events.append(event)
                    needsAttentionWhenRead.append(row?.needsAttention)
                    rowHeldWhenRead.append(row != nil)
                }
            }
        }

        func stop() { reader?.cancel() }
    }

    private func openedRow(_ world: ChannelWorld) async throws -> TerminalRef {
        try await world.projects.openSessionThrowing(for: world.projects.projects[0], kind: .terminal, show: false)
    }

    @Test(arguments: ControlTransport.allCases)
    func aRenameChangesWhatASecondStoreSees(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let opened = try await openedRow(world)
        let acting = await connected(world)
        let watching = await connected(world)

        try await acting.rename(terminal: opened.id, to: "Build box")
        #expect(world.projects.projects[0].terminals[0].displayName == "Build box")
        await controlUntil("the second store seeing the new name") {
            row(opened.id, in: watching)?.label == "Build box"
        }
        #expect(watching.workspaces == world.served)
    }

    @Test(arguments: ControlTransport.allCases)
    func sendReachesTheRowsSession(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let opened = try await openedRow(world)
        let store = await connected(world)

        try await store.send(terminal: opened.id, text: "ls -l")
        #expect(world.fake.sendCalls.map(\.sessionId) == [opened.sessionId])
        #expect(world.fake.sendCalls.map(\.text) == ["ls -l"])
    }

    @Test(arguments: ControlTransport.allCases)
    func anAgentIsListedAndOpensItsDefaultLine(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let agent = AgentDefinition(name: "Helper", command: "helper", defaultArguments: "--fast")
        world.projects.agents.append(agent)
        let store = await connected(world)
        await controlUntil("the agents part") { store.agents == ControlStateEncoder.agents(from: world.projects) }
        let listed = try #require(store.agents.first { $0.id == agent.id })
        #expect(listed == Agent(id: agent.id, name: "Helper", command: "helper", defaultArguments: "--fast"))
        #expect(store.agents.last == listed)

        let opened = try await store.openTerminal(in: store.workspaces[0].id, kind: "claude", agent: agent.id)
        #expect(world.fake.sendCalls.map(\.text) == ["helper --fast\n"])
        #expect(row(opened.terminal, in: store)?.kind == "claude")
        #expect(world.fake.opens == 1)
    }

    @Test(arguments: ControlTransport.allCases)
    func clearingAttentionLowersTheFlagOnASecondStore(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let opened = try await openedRow(world)
        let acting = await connected(world)
        let watching = await connected(world)
        let log = EventLog(watching)
        defer { log.stop() }

        world.projects.handle(.bell(sessionId: opened.sessionId))
        await controlUntil("the second store seeing the bell") { row(opened.id, in: watching)?.needsAttention == true }
        try await acting.clearAttention(terminal: opened.id)
        await controlUntil("the second store seeing the flag lowered") {
            row(opened.id, in: watching)?.needsAttention == false
        }
        await controlUntil("the second store told") { log.events.contains(.attentionCleared(terminal: opened.id)) }
        #expect(log.events == [.bell(terminal: opened.id), .attentionCleared(terminal: opened.id)])
        #expect(world.projects.attention.isEmpty)
    }

    /// The bell and the notification arrive as events, and the row carried the flag
    /// when each was read. That shows presence, and a reader that runs after the state
    /// would pass an event written first too. The order itself is proved where it is
    /// made, synchronously: `ControlSessionTests.aBellIsWrittenAfterTheStateThatShowsItsFlag`
    /// and the cases after it.
    @Test(arguments: ControlTransport.allCases)
    func aBellAndANotificationArriveAsEventsAfterTheStateTheyFollow(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let opened = try await openedRow(world)
        let first = await connected(world)
        let second = await connected(world)
        let log = EventLog(second)
        defer { log.stop() }
        _ = first

        world.projects.handle(.bell(sessionId: opened.sessionId))
        await controlUntil("the bell") { !log.events.isEmpty }
        world.projects.handle(.notification(sessionId: opened.sessionId, title: "Build", body: "failed"))
        await controlUntil("the notification") { log.events.count == 2 }

        #expect(log.events == [.bell(terminal: opened.id),
                               .notification(terminal: opened.id, title: "Build", body: "failed")])
        #expect(log.needsAttentionWhenRead == [true, true])
    }

    @Test(arguments: ControlTransport.allCases)
    func aProgramStatusReachesTheRowAndTheEvent(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        world.projects.notificationSource = .programStatus
        let opened = try await openedRow(world)
        let store = await connected(world)
        let log = EventLog(store)
        defer { log.stop() }

        world.projects.handle(.programStatus(sessionId: opened.sessionId, .report(.set(id: nil, ProgramStatusRecord(
            state: .blocked, kind: .question, app: "agent", msg: "go on?")))))
        let expected = ProgramStatus(state: .blocked, kind: .question, app: "agent", msg: "go on?")
        await controlUntil("the status on the row") { row(opened.id, in: store)?.status == expected }
        await controlUntil("the event") { !log.events.isEmpty }
        #expect(log.events == [.programStatus(terminal: opened.id, status: expected)])
        #expect(log.needsAttentionWhenRead == [true])
        #expect(store.workspaces == world.served)
    }

    /// MCP's spawn asks for the new terminal to be shown, which is `show_terminal` on
    /// the Unix socket and nothing on the WebSocket. The row does not exist when the
    /// client connects, so a client that holds it when it reads the event got the state
    /// first. The bell after it is the ordering proof of the absence: an event sent over
    /// the WebSocket for the spawn would arrive before it.
    @Test(arguments: ControlTransport.allCases)
    func showTerminalReachesTheLocalSocketAndNotTheWebSocket(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let store = await connected(world)
        #expect(store.workspaces.flatMap(\.terminals).isEmpty)
        let log = EventLog(store)
        defer { log.stop() }

        let router = MCPToolRouter(store: world.projects)
        let spawned = try await router.call("spawn_process",
                                            arguments: ["project_id": .string(world.projects.projects[0].id.uuidString)])
        let session = try #require(spawned["session_id"]?.stringValue)
        let spawnedRow = try #require(world.projects.projects[0].terminals.first { $0.sessionId == session })
        world.projects.handle(.bell(sessionId: session))
        await controlUntil("the bell") { log.events.contains(.bell(terminal: spawnedRow.id)) }

        switch transport {
        case .unixSocket:
            #expect(log.events == [.showTerminal(terminal: spawnedRow.id), .bell(terminal: spawnedRow.id)])
            // After the row: a row that did not exist at the connect was held when the
            // event was read.
            #expect(log.rowHeldWhenRead == [true, true])
        case .webSocket:
            #expect(log.events == [.bell(terminal: spawnedRow.id)])
        }
    }

    /// Workspace and group management through one store, each change seen in a
    /// second one. Each wait is for the state the change produces.
    @Test(arguments: ControlTransport.allCases)
    func managingWorkspacesAndGroupsShowsInASecondStore(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let acting = await connected(world)
        let watching = await connected(world)
        #expect(acting.supportsManagement)
        let first = try #require(acting.workspaces.first?.id)

        // Create.
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("added")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let added = try await acting.createWorkspace(at: folder.path)
        await controlUntil("the second store listing the new workspace") {
            watching.workspaces.map(\.id) == [first, added]
        }
        #expect(watching.workspaces.last?.path == folder.standardizedFileURL.path)

        // Move to the front.
        try await acting.moveWorkspace(added, before: first)
        await controlUntil("the second store seeing the new order") {
            watching.workspaces.map(\.id) == [added, first]
        }

        // Collapse.
        try await acting.setCollapsed(added, true)
        await controlUntil("the second store seeing it collapsed") {
            watching.workspaces.first?.collapsed == true
        }

        // Rename, with the name marked as custom.
        try await acting.renameWorkspace(added, to: "Renamed")
        await controlUntil("the second store seeing the new name") {
            watching.workspaces.first.map { $0.name == "Renamed" && $0.customName } == true
        }

        // A group, filed, and selected.
        let group = try await acting.createGroup(named: "Work")
        await controlUntil("the second store listing the group") {
            watching.groups?.groups.map(\.id) == [group]
        }
        try await acting.setGroup(of: added, to: group)
        await controlUntil("the second store seeing the workspace filed") {
            watching.workspaces.first?.group == group
        }
        try await acting.selectGroup(group)
        await controlUntil("the second store seeing the group selected") {
            watching.groups?.selected == group
        }

        // Deleting the group unfiles the workspace and clears the selection.
        try await acting.deleteGroup(group)
        await controlUntil("the second store seeing the group gone") {
            watching.groups?.groups.isEmpty == true && watching.groups?.selected == nil
                && watching.workspaces.first?.group == nil
        }

        // The folder browser sees the workspace added through the channel.
        let listing = try await acting.listDirectory(folder.deletingLastPathComponent().path)
        #expect(listing.entries.map(\.workspace) == [added])

        // Delete.
        try await acting.deleteWorkspace(added)
        await controlUntil("the second store seeing the workspace gone") {
            watching.workspaces.map(\.id) == [first]
        }
        #expect(watching.workspaces == world.served)
    }

    /// The `settings` part reaches the Unix socket's client with the values of the store, and again
    /// when one changes.
    @Test func aLocalStoreHasTheServersSettings() async throws {
        let world = try await ChannelWorld(.unixSocket)
        defer { world.shutDown() }
        world.projects.scrollbackLines = 5000
        world.projects.mcpStatus = .running(port: world.projects.mcpPort)
        let store = await connected(world)
        await controlUntil("the store having the settings") { store.supportsSettings }

        #expect(store.supportsSettings)
        #expect(store.settings == ControlStateEncoder.settings(from: world.projects))
        #expect(store.settings?.scrollbackLines == 5000)
        #expect(store.settings?.mcp.status == MCPState.Status.running)

        world.projects.mcpPort = world.projects.mcpPort == 4999 ? 4998 : 4999
        await controlUntil("the store seeing the new port") { store.settings?.mcp.port == world.projects.mcpPort }
        #expect(store.settings == ControlStateEncoder.settings(from: world.projects))
    }

    /// A client of `WS /control` is sent no `settings` part, at connect or later. The absence is shown by
    /// order: a setting changes, then a row is declared, and once the store shows the row
    /// (the `workspaces` part came after the change) it still has no settings.
    @Test func aWebSocketStoreIsNeverSentTheSettings() async throws {
        let world = try await ChannelWorld(.webSocket)
        defer { world.shutDown() }
        let store = await connected(world)
        #expect(!store.supportsSettings)

        world.projects.mcpPort = world.projects.mcpPort == 4999 ? 4998 : 4999
        world.projects.remoteStartupError = "Port in use"
        let before = store.workspaces[0].terminals.count
        world.projects.declareTerminalRow(slot: "after-the-setting", for: world.projects.projects[0].id)
        await controlUntil("the store showing the row declared after the change") {
            store.workspaces[0].terminals.count == before + 1
        }

        #expect(!store.supportsSettings)
        #expect(store.settings == nil)
    }

    /// The `notices` part reaches the Unix socket's client, and a dismissal there has the
    /// list without the notice by the time the call returns.
    @Test func aLocalStoreHasTheServersNoticesAndDismissesOne() async throws {
        let world = try await ChannelWorld(.unixSocket)
        defer { world.shutDown() }
        let id = try #require(world.projects.notices.raise("The settings could not be saved."))
        let store = await connected(world)
        await controlUntil("the store having the notices") { store.supportsNotices }

        #expect(store.notices == world.projects.notices.notices)

        try await store.dismissNotice(id)

        #expect(store.notices == [])
        #expect(world.projects.notices.notices.isEmpty)
    }

    /// A client of `WS /control` is sent no `notices` part, at connect or later. The absence is
    /// shown by order, as for the settings: a notice is raised, then a row is declared, and once the
    /// store shows the row it still has no notices.
    @Test func aWebSocketStoreIsNeverSentTheNotices() async throws {
        let world = try await ChannelWorld(.webSocket)
        defer { world.shutDown() }
        world.projects.notices.raise("before the connect")
        let store = await connected(world)
        #expect(!store.supportsNotices)

        world.projects.notices.raise("after the connect")
        let before = store.workspaces[0].terminals.count
        world.projects.declareTerminalRow(slot: "after-the-notice", for: world.projects.projects[0].id)
        await controlUntil("the store showing the row declared after the notice") {
            store.workspaces[0].terminals.count == before + 1
        }

        #expect(!store.supportsNotices)
        #expect(store.notices == nil)
    }

    /// The state before the response: when `updateSettings` returns, the store already has the new port.
    @Test func aLocalStoreChangesTheSettingsAndHasThemWhenTheCallReturns() async throws {
        let world = try await ChannelWorld(.unixSocket)
        defer { world.shutDown() }
        let store = await connected(world)
        await controlUntil("the store having the settings") { store.supportsSettings }
        let port = world.projects.mcpPort == 4999 ? 4998 : 4999

        try await store.updateSettings(SettingsUpdateParams(mcpPort: port))

        #expect(store.settings?.mcp.port == port)
        #expect(world.projects.mcpPort == port)
    }

    /// One serving store with both transports, as the app has: the remote fixture's source, dispatcher
    /// and hub are handed to a local server too. An agent a local client creates shows in a second
    /// local client and in the WebSocket client.
    @Test func anAgentCreatedByALocalStoreShowsInASecondLocalStoreAndInAWebSocketStore() async throws {
        let world = try await ChannelWorld(.webSocket)
        defer { world.shutDown() }
        let remote = try #require(world.remote)
        let path = NSTemporaryDirectory() + "lcs-\(UUID().uuidString.prefix(8)).sock"
        let server = LocalControlServer(path: path, source: remote.source, dispatcher: remote.dispatcher,
                                        events: remote.events)
        try server.start()
        defer { server.stop() }
        func localStore() -> WorkspaceStore {
            let store = WorkspaceStore(makeLink: { LocalControlLink(path: path) },
                                       requestTimeout: .seconds(10), retryDelay: .milliseconds(50))
            store.start()
            return store
        }
        let acting = localStore()
        let second = localStore()
        defer { acting.stop(); second.stop() }
        let webSocket = await connected(world)
        await controlUntil("both local stores connecting") { acting.state == .connected && second.state == .connected }

        let id = try await acting.createAgent(name: "Aider", command: "aider", defaultArguments: "--x")
        // The state came before the answer: no wait.
        #expect(acting.agents.contains { $0.id == id })

        await controlUntil("the second local store seeing the agent") { second.agents.contains { $0.id == id } }
        await controlUntil("the WebSocket store seeing the agent") { webSocket.agents.contains { $0.id == id } }
        #expect(world.projects.agents.contains { $0.id == id })
    }

    @Test func theSevenRequestsFromAWebSocketStoreAreUnknownMethodsAndChangeNothing() async throws {
        let world = try await ChannelWorld(.webSocket)
        defer { world.shutDown() }
        let store = await connected(world)
        let projects = world.projects
        let agents = projects.agents
        let port = projects.mcpPort
        let unknown = UUID()

        func refused(_ work: () async throws -> Void) async -> Bool {
            do { try await work() } catch let error as ControlError { return error.code == "unknown-method" } catch {}
            return false
        }
        #expect(await refused { try await store.updateSettings(SettingsUpdateParams(mcpPort: port + 1)) })
        #expect(await refused { try await store.restartMCP() })
        #expect(await refused { _ = try await store.remoteAccessURL() })
        #expect(await refused { _ = try await store.createAgent(name: "n", command: "c") })
        #expect(await refused { try await store.updateAgent(unknown, name: "x") })
        #expect(await refused { try await store.moveAgent(unknown, to: 0) })
        #expect(await refused { try await store.deleteAgent(unknown) })
        #expect(projects.mcpPort == port)
        #expect(projects.agents == agents)
    }

    /// Client one adds a folder whose `wietty.json` needs approval and is told so. Both
    /// stores show the pending lines, client two approves them, both show the
    /// definitions, and a definition client one sets shows in client two. Each wait is
    /// for the state.
    @Test(arguments: ControlTransport.allCases)
    func approvingAndEditingConfigShowsInASecondStore(transport: ControlTransport) async throws {
        let world = try await ChannelWorld(transport)
        defer { world.shutDown() }
        let one = await connected(world)
        let two = await connected(world)
        await controlUntil("both stores having a config part") { one.supportsConfig && two.supportsConfig }

        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("waiting")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try ConfigFile.write(WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["web": ProcessConfig(command: "echo waiting")]), in: folder)
        let created = try await one.addWorkspace(at: folder.path)
        #expect(created.needsApproval)
        await controlUntil("both stores showing the pending lines") {
            one.config(of: created.workspace)?.pending.isEmpty == false
                && two.config(of: created.workspace)?.pending.isEmpty == false
        }
        let pending = try #require(two.config(of: created.workspace)).pending
        #expect(world.projects.notices.messages.last == nil)

        try await two.approveConfig(of: created.workspace, commands: pending)
        await controlUntil("both stores showing the approved definitions") {
            [one, two].allSatisfy {
                $0.config(of: created.workspace).map { $0.pending.isEmpty && $0.processes.map(\.name) == ["web"] } == true
            }
        }

        try await one.setConfigItem(in: created.workspace, name: "unit",
                                    value: .test(TestValue(command: "swift test")))
        await controlUntil("the second store showing the test") {
            two.config(of: created.workspace)?.tests.map(\.name) == ["unit"]
        }
        #expect(two.config(of: created.workspace)?.tests.first?.value.command == "swift test")
    }

    /// Client one starts a process, client two's store sees its row running; client
    /// two stops it and client one sees it idle. Each wait is for the state.
    @Test func aProcessStartedByOneClientIsSeenAndStoppedByAnother() async throws {
        let launcher = FakeProcessLauncher()
        let fixture = try ControlServerFixture(events: true, launcher: launcher)
        defer { fixture.server.stop() }
        let project = fixture.store.projects[0]
        let config = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                     processes: ["web": ProcessConfig(command: "serve", kind: .longRunning)],
                                     tests: [:], checks: [:])
        fixture.store.processes.apply(config, projectId: project.id, directory: project.url)
        let path = fixture.path
        let make = { () -> WorkspaceStore in
            let store = WorkspaceStore(makeLink: { LocalControlLink(path: path) },
                                       requestTimeout: .seconds(10), retryDelay: .milliseconds(50))
            store.start()
            return store
        }
        let one = make(), two = make()
        defer { one.stop(); two.stop() }
        let job = JobRef(workspace: project.id, kind: .process, name: "web")
        func state(_ store: WorkspaceStore) -> JobState? {
            store.jobs(of: project.id)?.processes.first { $0.name == "web" }?.state
        }
        await controlUntil("both stores listing the idle process") {
            state(one) == .idle && state(two) == .idle
        }
        #expect(one.supportsJobs)

        try await one.startJob(job)
        await controlUntil("the second store seeing it running") { state(two) == .running }
        do { try await two.startJob(job); Issue.record("a second start was accepted") } catch {
            #expect((error as? ControlError)?.code == ControlErrorCode.invalid)
        }

        try await two.stopJob(job)
        #expect(launcher.last.handle.signals == [SIGINT])
        launcher.last.onExit(130)
        await controlUntil("the first store seeing it idle") { state(one) == .idle }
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
}
