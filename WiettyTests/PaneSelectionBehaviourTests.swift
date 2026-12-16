import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// One window of the app without its views: the core as the app builds it (a real
/// `GhosttyService` behind a host that draws nothing, a `ProjectStore`, the control
/// channel on a Unix socket in the temporary directory), and the frontend's half of
/// the selection wired by the app's own `TerminalSelectionWiring`: the local
/// `WorkspaceStore`, `TerminalSelection`, `PaneRouter` and the local section's
/// actions as `ContentView` makes them, and the store's events read by a
/// `ControlEventRouter` as `ContentView` reads them, so MCP's `show_terminal` moves
/// the pane the way it does in the app.
///
/// Every wait is `controlUntil`, which is bounded at ten seconds and waits for
/// something the test has caused. Nothing is proven by time passing: where a test
/// says the pane did not move, it first waits until this window's store holds the
/// state that could have moved it, makes the selection read that state, and then
/// looks.
@MainActor
final class LocalWindow {
    /// The core's terminals: a real `GhosttyService`, its hub and its stream server.
    let stack: GhosttyStack
    /// The window's half, on the core's stream socket, as the app builds it.
    let terminals: TerminalStack
    /// What builds the terminals' models, which can refuse one, the one way an open
    /// fails once the stack is up.
    let models = RefusingModels()
    let store: ProjectStore
    let server: LocalControlServer
    /// The core's events for the channel's sessions, as `CoreServers` makes it.
    let hub: ControlEventHub
    let path: String
    /// The window's own client of its core.
    let local: WorkspaceStore
    let selection: TerminalSelection
    let router: PaneRouter
    let busy = SectionBusy()
    let mcp: MCPToolRouter
    /// Reads this window's store's events, as `ContentView` does.
    let events: ControlEventRouter
    private(set) var failures: [ControlError] = []
    /// Every request to show a terminal the core raised (`StoreEvent.showTerminal`),
    /// which the control channel sends this window as `show_terminal`. Raised
    /// synchronously, so an empty list after the action is proof that none was.
    private(set) var showRequests: [String] = []
    private var others: [WorkspaceStore] = []
    private var madePanes: [TerminalPanes] = []
    private let suite = "test.\(UUID().uuidString)"
    /// The workspace's folder, removed again in `end`.
    private let folder: URL

    var workspace: UUID { store.projects[0].id }
    /// What the pane shows.
    var pane: PaneSelection { .resolve(local: selection.row, override: router.override) }
    /// The session on screen: the one the pane is drawn for (`TerminalSelection.current`).
    var onScreen: String? { selection.current }

    init() async throws {
        folder = TestScratch.root.appendingPathComponent("window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let core = GhosttyStack.testing(models: models)
        stack = core
        terminals = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: "/usr/bin/true",
                                  streamPath: core.localSocketPath, coreSetupError: { [weak core] in core?.setupError })
        store = ProjectStore(defaults: UserDefaults(suiteName: suite)!,
                             config: WiettyConfigFile.temporary(), service: stack.service,
                             gitProvider: FakeGitInfoProvider())
        try store.addProject(url: folder)
        path = NSTemporaryDirectory() + "win-\(UUID().uuidString.prefix(8)).sock"
        hub = ControlEventHub(store: store)
        server = LocalControlServer(path: path, source: ControlStateSource(store: store),
                                    dispatcher: ControlDispatcher(store: store), events: hub)
        try server.start()
        let path = path
        local = WorkspaceStore.local(path: { path }, requestTimeout: .seconds(10),
                                     retryDelay: .milliseconds(50))
        mcp = MCPToolRouter(store: store)
        let selection = TerminalSelection()
        let router = PaneRouter()
        self.selection = selection
        self.router = router
        events = ControlEventRouter(
            bells: BellNotifier(sink: FakeNotificationSink()),
            context: .init(appIsFrontmost: { true },
                           selection: { .resolve(local: selection.row, override: router.override) },
                           sound: { .systemDefault },
                           connectionName: { _ in nil },
                           showLocal: { router.show($0, local: selection) }))
        // The app's own wiring, not a copy of it.
        TerminalSelectionWiring.connect(selection: selection, router: router, local: local)
        events.follow(local, as: .local)
        store.events.subscribe { [weak self] event in
            if case let .showTerminal(session) = event { self?.showRequests.append(session) }
        }
        local.start()
        await controlUntil("the window's store connecting") { self.local.state == .connected }
    }

    func end() {
        madePanes.forEach { $0.closeAll() }
        local.stop()
        others.forEach { $0.stop() }
        server.stop()
        hub.stop()
        stack.shutDown()
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// What the pane draws for the selected row, put together as `TerminalPaneView`
    /// does it: from the store's state, the selection and the section's busy state,
    /// with the state of the session's pane when there is one (`paneModel(session:)`).
    func drawn(pane state: RemoteReconnectPolicy.State? = nil) -> TerminalPaneContent {
        TerminalPaneInputs.make(
            setupError: terminals.setupError, row: pane.localRow.map(RowAddress.local),
            workspaces: local.workspaces, lastSession: selection.current, actingOn: busy.actingOn,
            connected: local.state == .connected)
            .content(pane: state)
    }

    /// What the pane draws for the selected row, with the state of `model`'s pane.
    func drawn(_ model: PaneSessionModel) -> TerminalPaneContent {
        model.drawn(drawn(pane: model.pane?.state))
    }

    /// Panes of this window's terminals as the app has them, with each link a real
    /// `LocalSocketLink` to the stack's own `LocalStreamServer`, and plain surfaces and
    /// bridges, since the stack's host draws nothing. Closed in `end`.
    func panes() -> TerminalPanes {
        let path = stack.localSocketPath
        let panes = TerminalPanes.plain { LocalSocketLink(path: path, session: $0.session) }
        madePanes.append(panes)
        return panes
    }

    /// What `TerminalPaneView` draws the pane of `session` from, shown.
    func paneModel(session: String) -> PaneSessionModel {
        let model = PaneSessionModel(panes: panes(), ref: PaneSessionRef(source: .local, session: session))
        model.appear()
        return model
    }

    /// The local section's six actions, as `ContentView.localActions` makes them.
    var actions: SectionActions {
        SectionActions.local(
            on: local, busy: busy,
            failed: { [weak self] _, error in
                if let error = error as? ControlError { self?.failures.append(error) }
            },
            selection: { [unowned self] in self.pane },
            show: { [unowned self] in self.router.show($0, local: self.selection) })
    }

    /// Another client of the same core: a second window, or what an iPad will be.
    func otherClient() async -> WorkspaceStore {
        let path = path
        let other = WorkspaceStore.local(path: { path }, requestTimeout: .seconds(10),
                                         retryDelay: .milliseconds(50))
        others.append(other)
        other.start()
        await controlUntil("the other client connecting") { other.state == .connected }
        return other
    }

    /// A row as this window's store has it now.
    func row(_ terminal: UUID) throws -> (row: TerminalRow, workspace: Workspace) {
        try #require(SelectedRow.find(terminal, in: local.workspaces))
    }

    /// The first workspace, as this window's store has it.
    func card() throws -> Workspace {
        try #require(local.workspaces.first)
    }

    /// Opens a row in the core without anybody being asked to show it, and waits
    /// until this window's store has it.
    func openQuietly() async throws -> TerminalRef {
        let ref = try await store.openSessionThrowing(for: store.projects[0], kind: .terminal, show: false)
        await sees(ref.id, session: ref.sessionId)
        return ref
    }

    /// Closes a row's terminal and removes the row, in the core and through no
    /// client of the channel: MCP's `close_process`.
    func closeInCore(_ ref: TerminalRef) async throws {
        _ = try await mcp.call("close_process", arguments: ["session_id": .string(ref.sessionId)])
    }

    /// This window's store holds the row with that session, and the selection has
    /// read that state.
    func sees(_ terminal: UUID, session: String) async {
        await controlUntil("the row arriving with its session") {
            SelectedRow.find(terminal, in: self.local.workspaces)?.row.session == session
        }
        selection.read()
    }

    /// This window's store no longer has the row, and the selection has read that.
    func seesGone(_ terminal: UUID) async {
        await controlUntil("the row leaving") {
            SelectedRow.find(terminal, in: self.local.workspaces) == nil
        }
        selection.read()
    }
}

/// Which terminal the pane shows, through every path that can move it.
///
/// Written before selection left `GhosttyService`, against the behaviour as it was,
/// and carried through two moves since: to the frontend's `TerminalSelection`, and
/// from a session to a row. The cases are the ones a user would notice: clicking a
/// row, an agent calling `select_process`, a tap on the iPad, closing the terminal on
/// screen, and closing the last one.
@MainActor
@Suite struct PaneSelectionBehaviourTests {

    /// What can be read does not depend on what is on screen. Each terminal's
    /// screen is held by its model, so both read the same before the pane moves and
    /// after it, whichever one the pane shows.
    @Test func movingThePaneLeavesBothTerminalsReadable() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.openQuietly()
        let second = try await app.openQuietly()
        try await app.store.sendText("echo first-$((10+1))\n", toSessionId: first.sessionId)
        try await app.store.sendText("echo second-$((20+2))\n", toSessionId: second.sessionId)
        let models = try #require(app.stack.ghosttyService)
        await controlUntil("both terminals printing") {
            models.screenModel(for: first.sessionId)?.text(maxLines: 50).contains("first-11") == true
                && models.screenModel(for: second.sessionId)?.text(maxLines: 50).contains("second-22") == true
        }

        app.selection.select(row: second.id)
        #expect(app.onScreen == second.sessionId)
        #expect(try await app.store.readOutput(sessionId: first.sessionId, maxLines: 50).contains("first-11"))
        #expect(try await app.store.readOutput(sessionId: second.sessionId, maxLines: 50).contains("second-22"))

        app.selection.select(row: first.id)
        #expect(app.onScreen == first.sessionId)
        #expect(try await app.store.readOutput(sessionId: first.sessionId, maxLines: 50).contains("first-11"))
        #expect(try await app.store.readOutput(sessionId: second.sessionId, maxLines: 50).contains("second-22"))
    }

    /// Opening a terminal from the sidebar puts its row in the pane: the window
    /// selects the row the answer names. Every other case below starts from this.
    @Test func openingATerminalShowsIt() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.actions.openTerminal(try app.card())
        #expect(app.pane == .local(first.terminal))
        #expect(app.selection.current == first.session)
        #expect(app.onScreen == first.session)
        let second = try await app.actions.openTerminal(try app.card())
        #expect(app.pane == .local(second.terminal))
        #expect(app.onScreen == second.session)
        #expect(app.failures.isEmpty)
    }

    /// Case 1: a click on a local row. The row is selected at once, and its
    /// activation is sent after it.
    @Test func clickingALocalRowShowsThatTerminal() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.actions.openTerminal(try app.card())
        let second = try await app.actions.openTerminal(try app.card())
        #expect(app.pane == .local(second.terminal))

        let tapped = try app.row(first.terminal)
        #expect(try await app.actions.activate(tapped.row, tapped.workspace) == first.session)
        #expect(app.pane == .local(first.terminal))
        #expect(app.onScreen == first.session)
    }

    /// Case 2: an agent calling `select_process`. The core raises `show_terminal`
    /// for the row, and the window selects it when it reads the event.
    @Test func selectProcessShowsThatTerminal() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.openQuietly()
        let second = try await app.openQuietly()
        app.selection.select(row: second.id)

        let answer = try await app.mcp.call("select_process",
                                            arguments: ["session_id": .string(first.sessionId)])
        #expect(answer["found"]?.boolValue == true)
        await controlUntil("the pane moving to the row") { app.pane == .local(first.id) }
        #expect(app.onScreen == first.sessionId)
    }

    /// Case 4: closing the terminal on screen hands the pane to its neighbour,
    /// rather than leaving it empty with terminals still open. The window chooses,
    /// by `SelectionAfterRemoval`: the row below first, then the row above.
    @Test func closingTheDisplayedTerminalHandsThePaneToItsNeighbour() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        let b = try await app.openQuietly()
        let c = try await app.openQuietly()
        app.selection.select(row: b.id)

        let shown = try app.row(b.id)
        try await app.actions.close(shown.row, shown.workspace)
        await app.seesGone(b.id)
        #expect(app.pane == .local(c.id))
        #expect(app.onScreen == c.sessionId)

        // And with none below, the one above.
        let last = try app.row(c.id)
        try await app.actions.close(last.row, last.workspace)
        await app.seesGone(c.id)
        #expect(app.pane == .local(a.id))
        #expect(app.onScreen == a.sessionId)
        #expect(app.failures.isEmpty)
    }

    /// The core chose `terminals.keys.first` before, which is any terminal. Here
    /// the first row was opened first and the last one last, and neither is what a
    /// dictionary's order decides: the neighbour below is.
    @Test func theCoreAsksForNothingWhenTheDisplayedTerminalIsClosed() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        _ = try await app.openQuietly()
        let b = try await app.openQuietly()
        let c = try await app.openQuietly()
        app.selection.select(row: b.id)

        try await app.closeInCore(b)
        await app.seesGone(b.id)
        #expect(app.showRequests.isEmpty)
        #expect(app.pane == .local(c.id))
    }

    /// Case 5: closing the last one empties the pane.
    @Test func closingTheLastTerminalEmptiesThePane() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let only = try await app.actions.openTerminal(try app.card())
        #expect(app.onScreen == only.session)

        let shown = try app.row(only.terminal)
        try await app.actions.close(shown.row, shown.workspace)
        await app.seesGone(only.terminal)
        #expect(app.pane == .none)
        #expect(app.selection.current == nil)
        #expect(app.onScreen == nil)
    }

    /// Selecting a local row uncovers the pane: settings, a process log or a row of
    /// another Mac sits in front of the terminal until a local row is selected, and
    /// then it goes. Also for the row that was selected all along, which is the row
    /// a user taps to leave Settings.
    @Test func selectingALocalRowUncoversWhateverWasInFrontOfThePane() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.actions.openTerminal(try app.card())
        _ = try await app.openQuietly()

        app.router.show(.settings)
        #expect(app.pane == .settings)
        let tapped = try app.row(first.terminal)
        _ = try await app.actions.activate(tapped.row, tapped.workspace)
        #expect(app.router.override == nil)
        #expect(app.pane == .local(first.terminal))
    }

    /// The selected row leaving does not uncover the pane, whether a neighbour
    /// takes its place or nothing does: nobody asked for a terminal, and the panel
    /// someone is reading stays.
    @Test func aRowThatLeavesUnderAnOverrideLeavesTheOverrideInPlace() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        let b = try await app.openQuietly()
        app.selection.select(row: b.id)
        app.router.show(.settings)

        try await app.closeInCore(b)
        await app.seesGone(b.id)
        #expect(app.selection.row == a.id)
        #expect(app.router.override == .settings)

        try await app.closeInCore(a)
        await app.seesGone(a.id)
        #expect(app.selection.row == nil)
        #expect(app.onScreen == nil)
        #expect(app.router.override == .settings)
    }

    /// Closing a terminal that is not the one on screen leaves the pane alone.
    @Test func closingAnUndisplayedTerminalLeavesThePaneAlone() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.openQuietly()
        let second = try await app.openQuietly()
        app.selection.select(row: second.id)

        try await app.closeInCore(first)
        await app.seesGone(first.id)
        #expect(app.pane == .local(second.id))
        #expect(app.onScreen == second.sessionId)
    }
}

/// How often an observation announced a change. A box, because the announcement is
/// a sendable closure. Only ever touched on the main actor here.
private final class Announced: @unchecked Sendable {
    var count = 0

    /// Counts every change of what `read` reads, tracking it again after each
    /// announcement (on the next main turn), so a change announced twice counts twice.
    @MainActor
    func track(_ read: @escaping @MainActor () -> Any) {
        _ = withObservationTracking { read() } onChange: { [self] in
            count += 1
            DispatchQueue.main.async { MainActor.assumeIsolated { self.track(read) } }
        }
    }
}

@MainActor
private final class SentRows {
    var rows: [RowAddress] = []
}

/// Selection by row for the rows of this Mac: the pane follows its row through a
/// restart by anyone, is moved by no other client, and is still moved by MCP.
@MainActor
@Suite struct LocalRowSelectionTests {

    // MARK: A restart

    /// A restart from this window, of the row it shows: the answer selects nothing,
    /// the row is the same row, and the pane shows the session the row has now.
    @Test func aRestartFromThisWindowLeavesThePaneOnItsRow() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        _ = try await app.openQuietly()
        let shown = try await app.actions.openTerminal(try app.card())
        #expect(app.pane == .local(shown.terminal))

        let row = try app.row(shown.terminal)
        let restarted = try await app.actions.restart(row.row, row.workspace)
        #expect(restarted != shown.session)
        // The answer came after the state, so there is nothing to wait for.
        app.selection.read()
        #expect(app.pane == .local(shown.terminal))
        #expect(app.selection.current == restarted)
        #expect(app.onScreen == restarted)
        #expect(app.failures.isEmpty)
    }

    /// The same restart from another client. Nothing in this window asked for
    /// anything: its store got a state, and its pane is on the same row with the new
    /// session.
    @Test func aRestartFromAnotherClientLeavesThisWindowsPaneOnItsRow() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let other = try await app.openQuietly()
        let shown = try await app.openQuietly()
        app.selection.select(row: shown.id)
        let client = await app.otherClient()

        let restarted = try await client.restart(terminal: shown.id)
        #expect(restarted != shown.sessionId)
        await app.sees(shown.id, session: restarted)
        #expect(app.pane == .local(shown.id))
        #expect(app.selection.current == restarted)
        #expect(app.onScreen == restarted)
        _ = other
    }

    /// And nobody has to read for it: the selection follows the store by
    /// observation, a main actor turn after the state.
    @Test func theSelectionFollowsARestartByItself() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let shown = try await app.openQuietly()
        app.selection.select(row: shown.id)
        let client = await app.otherClient()

        let restarted = try await client.restart(terminal: shown.id)
        await controlUntil("the pane following its row") { app.selection.current == restarted }
        #expect(app.selection.row == shown.id)
        #expect(app.onScreen == restarted)
    }

    /// A restart of the row on screen while something covers the terminal leaves
    /// the cover where it is: the selection followed, and nobody selected anything.
    /// Before selection went by row, the core asked for the new session to be shown
    /// here, which brought the user back to the terminal.
    @Test func aRestartUnderAnOverrideLeavesTheOverrideInPlace() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let shown = try await app.openQuietly()
        app.selection.select(row: shown.id)
        let client = await app.otherClient()
        let log = ProcessLogRef(section: .local, job: JobRef(workspace: app.workspace, kind: .process, name: "npm"))

        for cover in [PaneOverride.settings, .log(log), .workspaceSettings(WorkspaceAddress(section: .local, workspace: app.workspace)),
                      .remote(RowAddress(source: .connection(UUID()), terminal: UUID()))] {
            app.router.show(cover)
            let before = try app.row(shown.id).row.session
            let restarted = try await client.restart(terminal: shown.id)
            #expect(restarted != before)
            await app.sees(shown.id, session: restarted)
            #expect(app.router.override == cover)
            #expect(app.selection.row == shown.id)
            #expect(app.selection.current == restarted)
        }
    }

    /// A revival is the same to the pane: the row on screen was stopped, and
    /// another client starts it again.
    @Test func aRevivalFromAnotherClientLeavesThisWindowsPaneOnItsRow() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let shown = try await app.openQuietly()
        app.selection.select(row: shown.id)
        let client = await app.otherClient()

        // The stop has been answered, so the terminal has ended in the core. The
        // row keeps its session, and the pane keeps the row.
        try await client.stop(terminal: shown.id)
        app.selection.read()
        #expect(app.pane == .local(shown.id))
        #expect(app.selection.current == shown.sessionId)

        let revived = try await client.activate(terminal: shown.id)
        #expect(revived != shown.sessionId)
        await app.sees(shown.id, session: revived)
        #expect(app.pane == .local(shown.id))
        #expect(app.onScreen == revived)
    }

    // MARK: A session that goes, with nothing else changing

    /// A restart by MCP, or by another client, that closes the session and cannot
    /// open the next: the row keeps its session, no state is sent, nothing of this
    /// window was busy and the selection is what it was. The window still draws the
    /// row's terminal; what changed is that the session ended, and the pane that
    /// shows it is told so by its link. Whoever reads what the pane draws inside
    /// observation tracking is told of exactly that, and reads the held back stopped
    /// screen with Restart, never the placeholder.
    @Test func aSurfaceThatGoesWithNothingElseChangingIsObservedByThePane() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        _ = try await app.openQuietly()
        let shown = try await app.openQuietly()
        app.selection.select(row: shown.id)
        #expect(app.drawn() == .surface(bar: nil))
        let model = app.paneModel(session: shown.sessionId)
        await controlUntil("the pane live") { model.pane?.state == .live }

        // Tracked again after every announcement, so a change announced twice is
        // counted twice.
        let announced = Announced()
        #expect(app.drawn(model) == .surface(bar: nil))
        // What the pane's view reads of its pane, so only the pane's own change counts.
        announced.track { model.pane?.state as Any }
        let state = app.local.workspaces

        app.models.refuseNext = true
        await #expect(throws: (any Error).self) {
            _ = try await app.mcp.call("restart_process",
                                       arguments: ["session_id": .string(shown.sessionId)])
        }
        await controlUntil("the pane told the session ended") { model.pane?.state == .ended }
        // Turns for anything else that would announce to land.
        for _ in 0..<20 { await Task { @MainActor in }.value }
        #expect(announced.count == 1)
        #expect(app.store.session(withRefId: shown.id)?.ref.sessionId == shown.sessionId)
        #expect(app.local.workspaces == state)
        #expect(app.selection.row == shown.id)
        #expect(app.selection.current == shown.sessionId)
        #expect(!app.busy.isBusy)
        #expect(app.drawn() == .surface(bar: nil))
        model.update()
        #expect(app.drawn(model) == .ended(isAgent: false, canRestart: true))
    }

    /// A terminal of this Mac that ends by itself (its shell exits). The core records
    /// the end, the `workspaces` part carries the row with the empty job name, and the
    /// pane draws the stopped screen with Restart from that state and opens no pane.
    /// The monitor is started here as `CoreRuntime.start` starts it, since only it tells
    /// the core that a terminal ended.
    @Test func aTerminalThatEndsByItselfIsStoppedOnceTheStateSaysSo() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let core = app.store
        app.stack.monitor.start { core.handle($0) }
        let shown = try await app.openQuietly()
        app.selection.select(row: shown.id)
        let model = app.paneModel(session: shown.sessionId)
        await controlUntil("the pane live") { model.pane?.state == .live }
        #expect(app.drawn(model) == .surface(bar: nil))

        try await app.store.sendText("exit\n", toSessionId: shown.sessionId)
        await controlUntil("the state saying the terminal ended") {
            SelectedRow.find(shown.id, in: app.local.workspaces)?.row.ended == true
        }
        #expect(app.drawn(model) == .stopped(isAgent: false, canRestart: true))
        #expect(app.drawn(pane: .live) == .stopped(isAgent: false, canRestart: true))
        #expect(TerminalPaneInputs.make(setupError: nil, row: .local(shown.id), workspaces: app.local.workspaces,
                                        lastSession: app.selection.current, actingOn: nil,
                                        connected: true).opens == nil)
    }

    /// This window's own restart of the row on screen, seen from the pane: while it
    /// is awaited the section says which row it is for, which is what makes the pane
    /// draw nothing once the old surface is gone, and when it has answered the pane
    /// draws the terminal of the new session.
    @Test func thisWindowsRestartIsNothingAndThenTheTerminal() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let shown = try await app.actions.openTerminal(try app.card())
        #expect(app.drawn() == .surface(bar: nil))
        let row = try app.row(shown.terminal)
        let actions = app.actions
        let restarting = Task { try await actions.restart(row.row, row.workspace) }
        // The restart has claimed the section and its request is on its way.
        await Task { @MainActor in }.value
        #expect(app.busy.actingOn == shown.terminal)
        let restarted = try await restarting.value
        // Before the selection has read anything: the pane reads the store itself.
        #expect(app.drawn() == .surface(bar: nil))
        #expect(try app.row(shown.terminal).row.session == restarted)
        #expect(app.busy.actingOn == nil)
    }

    // MARK: A key typed in the pane

    /// A key typed in the surface of a pane of this Mac's terminal lowers the flag of
    /// the row that pane shows, found by the pane's session, whatever the selection
    /// is, and nothing of any other row. One request for the bell, however many keys.
    @Test func aKeyInALocalPaneClearsItsRowsAttention() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let other = try await app.openQuietly()
        let shown = try await app.openQuietly()
        // The selection is the other row: the key is the pane's, not the selection's.
        app.selection.select(row: other.id)
        let panes = app.panes()
        let pane = panes.open(PaneSessionRef(source: .local, session: shown.sessionId))
        await controlUntil("the pane's surface") { pane.surfaceId != nil }
        let surface = try #require(pane.surfaceId)
        func flagged(_ ref: TerminalRef) -> Bool {
            SelectedRow.find(ref.id, in: app.local.workspaces)?.row.needsAttention == true
        }
        app.store.handle(.bell(sessionId: shown.sessionId))
        app.store.handle(.bell(sessionId: other.sessionId))
        await controlUntil("both flags up") { flagged(shown) && flagged(other) }

        let sent = SentRows()
        let local = app.local
        let attention = TypedKeyAttention { address in
            sent.rows.append(address)
            try await local.clearAttention(terminal: address.terminal)
        }
        let workspaces: (SectionSource) -> [Workspace] = { _ in app.local.workspaces }
        // A key in a surface whose id no pane has is not this path's.
        attention.typed(inSurface: shown.sessionId, panes: panes, selection: app.pane, workspaces: workspaces)
        for _ in 0..<3 {
            attention.typed(inSurface: surface, panes: panes, selection: app.pane, workspaces: workspaces)
        }
        await controlUntil("the shown row's flag lowered") { !flagged(shown) }
        #expect(sent.rows == [.local(shown.id)])
        #expect(flagged(other))
    }

    // MARK: The close binding in the pane

    /// The `close_surface` binding pressed in the live pane of a terminal of this Mac
    /// closes its row through the local section, as `ContentView` wires it
    /// (`LocalRows.closeHandler`), and the row leaves the state.
    @Test func theCloseBindingInALocalPaneClosesItsRow() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let kept = try await app.openQuietly()
        let shown = try await app.openQuietly()
        let panes = app.panes()
        let actions = app.actions
        panes.onCloseRow = LocalRows.closeHandler(workspaces: { app.local.workspaces },
                                                  close: { try await actions.close($0, $1) })
        let pane = panes.open(PaneSessionRef(source: .local, session: shown.sessionId))
        await controlUntil("the pane live") { pane.state == .live }
        let surface = try #require(pane.surfaceId)
        panes.closeRequested(surface: surface, processAlive: true)
        await app.seesGone(shown.id)
        #expect(SelectedRow.find(kept.id, in: app.local.workspaces) != nil)
        #expect(app.failures.isEmpty)
    }

    /// Which row the handler closes: the row of the local state with the ref's
    /// session; nothing for a session no row has, nor for a ref of another Mac.
    @Test func theCloseHandlerClosesOnlyTheLocalRowWithThePanesSession() async {
        let row = TerminalRow(id: UUID(), session: "gt:1", label: "zsh", kind: RowKind.terminal,
                              running: true, exited: false, needsAttention: false)
        let workspace = Workspace(id: UUID(), name: "demo", terminals: [row])
        let closed = SentRows()
        let handler = LocalRows.closeHandler(workspaces: { [workspace] }, close: { row, _ in
            closed.rows.append(.local(row.id))
        })
        handler(PaneSessionRef(source: .connection(UUID()), session: "gt:1"))
        handler(PaneSessionRef(source: .local, session: "gt:other"))
        handler(PaneSessionRef(source: .local, session: "gt:1"))
        await controlUntil("the close") { !closed.rows.isEmpty }
        for _ in 0..<20 { await Task { @MainActor in }.value }
        #expect(closed.rows == [.local(row.id)])
    }

    // MARK: Another client does not move this window's pane

    /// The serving Mac's window shows A. Another client restarts B, opens a
    /// terminal and an agent, taps B and closes B: the pane stays on A, with A's
    /// session, and the core raised no `show_terminal`.
    @Test func nothingAnotherClientDoesToOtherRowsMovesThisWindowsPane() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        let b = try await app.openQuietly()
        app.selection.select(row: a.id)
        let client = await app.otherClient()

        let restarted = try await client.restart(terminal: b.id)
        await app.sees(b.id, session: restarted)
        #expect(app.pane == .local(a.id))

        let opened = try await client.openTerminal(in: app.workspace, kind: RowKind.terminal)
        await app.sees(opened.terminal, session: opened.session)
        #expect(app.pane == .local(a.id))

        #expect(try await client.activate(terminal: b.id) == restarted)
        try await client.close(terminal: b.id)
        await app.seesGone(b.id)
        #expect(app.pane == .local(a.id))
        #expect(app.selection.current == a.sessionId)
        #expect(app.onScreen == a.sessionId)
        #expect(app.showRequests.isEmpty)
    }

    /// The same with something covering the terminal: an open by another client
    /// does not take Settings away either.
    @Test func anOpenFromAnotherClientLeavesAnOverrideInPlace() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        app.selection.select(row: a.id)
        app.router.show(.settings)
        let client = await app.otherClient()

        let opened = try await client.openTerminal(in: app.workspace, kind: RowKind.terminal)
        await app.sees(opened.terminal, session: opened.session)
        #expect(app.pane == .settings)
        #expect(app.selection.row == a.id)
    }

    /// With nothing selected, an open by another client selects nothing.
    @Test func anOpenFromAnotherClientSelectsNothingInAnEmptyPane() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let client = await app.otherClient()
        let opened = try await client.openTerminal(in: app.workspace, kind: RowKind.terminal)
        await app.sees(opened.terminal, session: opened.session)
        #expect(app.pane == .none)
        #expect(app.onScreen == nil)
    }

    /// A close of the row on screen by another client: this window chooses its own
    /// next row, the neighbour below.
    @Test func aCloseFromAnotherClientHandsThePaneToTheNeighbour() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        _ = try await app.openQuietly()
        let b = try await app.openQuietly()
        let c = try await app.openQuietly()
        app.selection.select(row: b.id)
        let client = await app.otherClient()

        try await client.close(terminal: b.id)
        await app.seesGone(b.id)
        #expect(app.pane == .local(c.id))
        #expect(app.onScreen == c.sessionId)
    }

    // MARK: MCP still moves the pane

    /// `spawn_process`: the core raises `show_terminal` once the row has the new
    /// session, after the state that carries it, and the window selects the row
    /// when it reads the event.
    @Test func mcpSpawnProcessMovesThePaneToTheNewRow() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        app.selection.select(row: a.id)
        app.router.show(.settings)

        let spawned = try await app.mcp.call("spawn_process",
                                             arguments: ["project_id": .string(app.workspace.uuidString)])
        let session = try #require(spawned["session_id"]?.stringValue)
        let row = try #require(app.store.projects[0].terminals.first { $0.sessionId == session })
        await controlUntil("the pane moving to the spawned row") { app.selection.row == row.id }
        #expect(app.selection.current == session)
        #expect(app.onScreen == session)
        // MCP asked for a terminal, so what covered it went.
        #expect(app.router.override == nil)
        #expect(app.showRequests == [session])
    }

    /// `select_process` under a cover takes the cover away too.
    @Test func mcpSelectProcessMovesThePaneAndUncoversIt() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        let b = try await app.openQuietly()
        app.selection.select(row: a.id)
        app.router.show(.settings)

        _ = try await app.mcp.call("select_process", arguments: ["session_id": .string(b.sessionId)])
        await controlUntil("the pane moving to the row and uncovered") { app.pane == .local(b.id) }
        #expect(app.router.override == nil)
        #expect(app.onScreen == b.sessionId)
    }

    /// `restart_process` of a row that is not on screen: the pane goes to it, with
    /// its new session, as it did.
    @Test func mcpRestartProcessMovesThePaneToTheRestartedRow() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        let b = try await app.openQuietly()
        app.selection.select(row: a.id)

        let answer = try await app.mcp.call("restart_process",
                                            arguments: ["session_id": .string(b.sessionId)])
        let session = try #require(answer["session_id"]?.stringValue)
        #expect(session != b.sessionId)
        await controlUntil("the pane moving to the restarted row") { app.selection.row == b.id }
        #expect(app.selection.current == session)
        #expect(app.onScreen == session)
    }

    /// And of the row that is on screen: the pane stays on it and shows the new
    /// session.
    @Test func mcpRestartProcessOfTheRowOnScreenKeepsThePaneOnIt() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        _ = try await app.openQuietly()
        let b = try await app.openQuietly()
        app.selection.select(row: b.id)

        let answer = try await app.mcp.call("restart_process",
                                            arguments: ["session_id": .string(b.sessionId)])
        let session = try #require(answer["session_id"]?.stringValue)
        await controlUntil("the pane showing the new session") { app.selection.current == session }
        #expect(app.selection.row == b.id)
        #expect(app.onScreen == session)
    }

    // MARK: An answer that comes late

    /// An open is awaited, and the user selects another row meanwhile: the pane
    /// stays where they put it when the answer arrives.
    @Test func anAnswerDoesNotPullThePaneBackFromWhatTheUserChoseMeanwhile() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        let b = try await app.openQuietly()
        app.selection.select(row: a.id)

        let card = try app.card()
        let actions = app.actions
        let opening = Task { try await actions.openTerminal(card) }
        // The open has claimed the section and is on its way: now the user moves.
        await controlUntil("the open being under way") { app.busy.isBusy }
        app.selection.select(row: b.id)
        let opened = try await opening.value
        #expect(app.pane == .local(b.id))
        #expect(try app.row(opened.terminal).row.session == opened.session)
        #expect(app.failures.isEmpty)
    }

    /// A tap on a row that another client closed in that moment: the row is selected
    /// at once, its activation fails as not found, and the pane does not stay on a
    /// row that is gone. The next state hands it to the neighbour.
    @Test func aTapOnARowThatWasJustClosedDoesNotLeaveThePaneOnIt() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let a = try await app.openQuietly()
        let b = try await app.openQuietly()
        app.selection.select(row: a.id)
        // The row as the card had it, and then the core loses it.
        let tapped = try app.row(b.id)
        try await app.closeInCore(b)

        await #expect(throws: ControlError.self) {
            _ = try await app.actions.activate(tapped.row, tapped.workspace)
        }
        #expect(app.failures.map(\.code) == [ControlErrorCode.notFound])
        await app.seesGone(b.id)
        #expect(app.pane == .local(a.id))
        #expect(app.onScreen == a.sessionId)
    }
}

/// That the store raises the request the pane moves on (`show_terminal`), for the
/// one outside caller that may still move it, an agent's `select_process`, and for
/// its own activation when that is asked to show, and that the window's reader of
/// its store's events moves the pane on it.
@MainActor
@Suite struct ShowTerminalRequestTests {

    /// `MCPToolRouter.selectProcess` calls `store.focus`, and the pane ends up on
    /// the row that has that session.
    @Test func storeFocusPutsTheRowOnScreen() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.openQuietly()
        let second = try await app.openQuietly()
        app.selection.select(row: second.id)

        _ = try await app.store.focus(sessionId: first.sessionId)
        await controlUntil("the pane moving to the row") { app.pane == .local(first.id) }
        #expect(app.selection.current == first.sessionId)
    }

    /// The store's own activation asks for a live row to be shown by default.
    /// Nothing in the app calls it that way any more: the control channel's
    /// dispatcher passes `show: false`.
    @Test func activatingALiveRowTheOldWayPutsItOnScreen() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.openQuietly()
        let second = try await app.openQuietly()
        app.selection.select(row: second.id)

        let project = app.store.projects[0]
        try await app.store.activateThrowing(project.terminals[0], in: project)
        await controlUntil("the pane moving to the row") { app.pane == .local(first.id) }
    }

    /// The channel's activation asks for nothing: a tap by another client moves no
    /// pane here.
    @Test func activatingThroughTheChannelAsksForNothing() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.openQuietly()
        let second = try await app.openQuietly()
        app.selection.select(row: second.id)
        let client = await app.otherClient()

        #expect(try await client.activate(terminal: first.id) == first.sessionId)
        app.selection.read()
        #expect(app.pane == .local(second.id))
        #expect(app.showRequests.isEmpty)
    }

    /// A `show_terminal` for a row the local state lacks (closed since, or not this
    /// window's) selects nothing: the pane stays on its row, and what covers it stays.
    @Test func showTerminalForARowTheStateLacksMovesNothing() async throws {
        let app = try await LocalWindow()
        defer { app.end() }
        let first = try await app.openQuietly()
        app.selection.select(row: first.id)
        app.router.show(.settings)

        app.events.handle(.showTerminal(terminal: UUID()), from: .local, workspaces: app.local.workspaces)
        #expect(app.selection.row == first.id)
        #expect(app.selection.current == first.sessionId)
        #expect(app.router.override == .settings)

        app.router.clear()
        app.events.handle(.showTerminal(terminal: UUID()), from: .local, workspaces: app.local.workspaces)
        #expect(app.pane == .local(first.id))
        #expect(app.onScreen == first.sessionId)
    }
}
