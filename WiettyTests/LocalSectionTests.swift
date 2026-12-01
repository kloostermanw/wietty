import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The local section's store: the package's `WorkspaceStore` as `WorkspaceStore.local`
/// makes it, on `LocalControlLink`, against a real `LocalControlServer` on a socket
/// in the temporary directory.
///
/// Every wait is bounded by `controlUntil` (ten seconds) and waits for something the
/// test has caused. Where a reconnect is waited for, the retry delay is 50 ms.
@Suite @MainActor struct LocalWorkspaceStoreTests {
    private final class Paths {
        var asked = 0
    }

    private func store(_ fixture: ControlServerFixture, retry: Duration = .milliseconds(50)) -> WorkspaceStore {
        let path = fixture.path
        return WorkspaceStore.local(path: { path }, requestTimeout: .seconds(10), retryDelay: retry)
    }

    /// The store connects and holds what the core serves: the encoder's own value
    /// for the core's store, which is what the section draws.
    @Test func itHoldsTheWorkspacesItsCoreServes() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        _ = try await fixture.store.openSessionThrowing(for: fixture.store.projects[0], kind: .claude)
        let store = store(fixture)
        defer { store.stop() }
        // A local store is no connection's.
        #expect(store.connection == nil)
        #expect(store.state == .connecting)
        #expect(store.workspaces.isEmpty)

        store.start()
        await controlUntil("the store connecting") { store.state == .connected }
        #expect(store.workspaces == ControlStateEncoder.workspaces(from: fixture.store))
        #expect(store.workspaces.first?.terminals.count == 1)

        // And it follows the core: a title that changes arrives as the next state.
        fixture.store.handle(.title(sessionId: fixture.store.projects[0].terminals[0].sessionId,
                                    name: "running tests"))
        await controlUntil("the title arriving") {
            store.workspaces.first?.terminals.first?.label == "running tests"
        }
        #expect(store.workspaces == ControlStateEncoder.workspaces(from: fixture.store))
    }

    /// No probe: the server going away makes the store unreachable, never
    /// `unauthorized` or `incompatible`, and it comes back by itself when the server
    /// does.
    @Test func aServerThatGoesMakesItUnreachableAndItComesBackByItself() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        let store = store(fixture)
        defer { store.stop() }
        store.start()
        await controlUntil("the store connecting") { store.state == .connected }

        fixture.server.stop()
        await controlUntil("the store noticing") { store.state != .connected }
        // Straight to unreachable or, a retry later, connecting. Nothing else.
        #expect([.unreachable, .connecting].contains(store.state))

        try fixture.server.start()
        await controlUntil("the store coming back") { store.state == .connected }
        #expect(store.workspaces == ControlStateEncoder.workspaces(from: fixture.store))
    }

    /// With nothing listening (`ENOENT`: no socket at the path) the link closes at
    /// once, and the store is unreachable having asked for one link. Its next is
    /// behind the retry delay, here an hour, so none is asked for in this test.
    @Test func withNothingListeningItIsUnreachableAfterOneLink() async {
        let paths = Paths()
        let nowhere = NSTemporaryDirectory() + "none-\(UUID().uuidString.prefix(8)).sock"
        let store = WorkspaceStore.local(path: { paths.asked += 1; return nowhere },
                                         requestTimeout: .seconds(10), retryDelay: .seconds(3600))
        defer { store.stop() }
        store.start()
        await controlUntil("the store giving up on the link") { store.state == .unreachable }
        #expect(paths.asked == 1)
    }

    /// A socket file nobody listens on (`ECONNREFUSED`) is the same to the store.
    @Test func aSocketNobodyListensOnIsUnreachableToo() async throws {
        let fixture = try ControlServerFixture()
        let path = fixture.path
        fixture.server.stop()
        // What a server that died without unlinking leaves: a bound socket, closed.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        close(fd)
        defer { unlink(path) }

        let paths = Paths()
        let store = WorkspaceStore.local(path: { paths.asked += 1; return path },
                                         requestTimeout: .seconds(10), retryDelay: .seconds(3600))
        defer { store.stop() }
        store.start()
        await controlUntil("the store giving up on the link") { store.state == .unreachable }
        #expect(paths.asked == 1)
    }

    /// The server closes a link above its cap without a word. The store reads that
    /// as unreachable and gets in by itself once there is room.
    @Test func refusedAtTheCapItWaitsAndGetsInWhenThereIsRoom() async throws {
        let fixture = try ControlServerFixture(maxConnections: 1)
        defer { fixture.server.stop() }
        let holder = LocalControlLink(path: fixture.path)
        holder.start()
        holder.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the cap being reached") { fixture.source.subscriberCount == 1 }

        let store = store(fixture)
        defer { store.stop() }
        store.start()
        await controlUntil("the store being refused") { store.state == .unreachable }
        #expect(fixture.server.sessionsMade == 1)

        holder.stop()
        await controlUntil("the store getting in") { store.state == .connected }
    }

    /// No path that fits a socket address: no link can be made, and the store says
    /// unreachable at once.
    @Test func withoutAPathItIsUnreachableAtOnce() {
        let store = WorkspaceStore.local(path: { nil })
        store.start()
        #expect(store.state == .unreachable)
        store.stop()
    }
}

/// The local section's six actions, as `ContentView` makes them
/// (`SectionActions.local`), on a real local store against a real core: each goes
/// through the control channel, and a failure comes back on it.
@Suite @MainActor struct LocalSectionActionsTests {
    /// What the window saw of its actions.
    private final class Window {
        var shown: [String] = []
        var uncovered = 0
        var failures: [(action: SectionAction, error: ControlError?)] = []
    }

    private struct World {
        let fixture: ControlServerFixture
        let store: WorkspaceStore
        let busy: SectionBusy
        let window: Window
        let actions: SectionActions
    }

    private func world(gitProvider: GitInfoProviding = FakeGitInfoProvider()) async throws -> World {
        let fixture = try ControlServerFixture(gitProvider: gitProvider)
        let path = fixture.path
        let store = WorkspaceStore.local(path: { path }, requestTimeout: .seconds(10),
                                         retryDelay: .milliseconds(50))
        store.start()
        await controlUntil("the store connecting") { store.state == .connected }
        let busy = SectionBusy()
        let window = Window()
        let actions = SectionActions.local(
            on: store, busy: busy,
            failed: { action, error in window.failures.append((action, error as? ControlError)) },
            uncover: { window.uncovered += 1 },
            show: { window.shown.append($0) })
        return World(fixture: fixture, store: store, busy: busy, window: window, actions: actions)
    }

    private func end(_ world: World) {
        world.store.stop()
        world.fixture.server.stop()
    }

    /// An open is the dispatcher's open: the core's service is asked without a show
    /// (the store's own open, which the window called before, asks with one), the
    /// row is in the store's state when the answer arrives, and the window shows the
    /// session the answer names.
    @Test func anOpenGoesThroughTheChannelAndTheWindowShowsItsSession() async throws {
        let world = try await world()
        defer { end(world) }
        let workspace = try #require(world.store.workspaces.first)

        let opened = try await world.actions.openTerminal(workspace)
        #expect(world.fixture.fake.openShows == [false])
        let row = try #require(world.store.workspaces.first?.terminals.first)
        #expect(row.id == opened.terminal)
        #expect(row.session == opened.session)
        #expect(row.kind == RowKind.terminal)
        #expect(world.window.shown == [opened.session])

        let agent = try await world.actions.openClaude(workspace)
        #expect(world.fixture.fake.openShows == [false, false])
        #expect(world.store.workspaces.first?.terminals.last?.kind == RowKind.claude)
        #expect(world.window.shown == [opened.session, agent.session])
        #expect(world.window.failures.isEmpty)
        #expect(!world.busy.isBusy)
    }

    /// Activate, restart, stop and close reach the core's service through the
    /// dispatcher, by the row's id.
    @Test func theOtherFourGoThroughTheChannel() async throws {
        let world = try await world()
        defer { end(world) }
        let fake = world.fixture.fake
        let workspace = try #require(world.store.workspaces.first)
        let opened = try await world.actions.openTerminal(workspace)
        func row() throws -> (TerminalRow, Workspace) {
            let workspace = try #require(world.store.workspaces.first)
            return (try #require(workspace.terminals.first { $0.id == opened.terminal }), workspace)
        }

        // A live row: the probe is the dispatcher's activation, and nothing is opened.
        var (current, shownIn) = try row()
        #expect(try await world.actions.activate(current, shownIn) == opened.session)
        #expect(fake.focusCalls == [opened.session])
        #expect(world.window.uncovered == 1)

        // A restart closes the session and opens the row's next, with no show asked
        // of the core: the window shows the session the answer names.
        (current, shownIn) = try row()
        let restarted = try await world.actions.restart(current, shownIn)
        #expect(fake.closeCalls == [opened.session])
        #expect(fake.openShows == [false, false])
        #expect(restarted != opened.session)
        #expect(try row().0.session == restarted)
        #expect(world.window.shown.last == restarted)

        (current, shownIn) = try row()
        try await world.actions.stop(current, shownIn)
        #expect(fake.stopCalls == [restarted])
        #expect(try row().0.session == restarted)

        (current, shownIn) = try row()
        let shownBefore = world.window.shown
        try await world.actions.close(current, shownIn)
        #expect(fake.closeCalls == [opened.session, restarted])
        #expect(world.store.workspaces.first?.terminals.isEmpty == true)
        // A stop and a close show nothing.
        #expect(world.window.shown == shownBefore)
        #expect(world.window.failures.isEmpty)
    }

    /// A failure is the server's `ControlError`, handed to the window's alert with
    /// the core's words. The core's own alert sentence (`lastError`), which is where
    /// these actions reported while they called `ProjectStore`, stays empty.
    @Test func aFailureComesBackAsAControlErrorAndNotInLastError() async throws {
        let world = try await world()
        defer { end(world) }
        let workspace = try #require(world.store.workspaces.first)
        world.fixture.fake.openErrorToThrow = .failed("no pty left")

        await #expect(throws: ControlError.self) { _ = try await world.actions.openTerminal(workspace) }
        #expect(world.window.failures.count == 1)
        #expect(world.window.failures.first?.action == .openTerminal)
        #expect(world.window.failures.first?.error?.code == "failed")
        #expect(world.window.failures.first?.error?.message == "no pty left")
        #expect(world.fixture.store.lastError == nil)
        #expect(world.window.shown.isEmpty)
        #expect(!world.busy.isBusy)
        // What the alert then says, with no section named.
        let alert = ActionAlert.failed(.openTerminal, on: nil, error: world.window.failures[0].error!)
        #expect(alert == ActionAlert(title: "Could not open a terminal", message: "no pty left"))
    }

    /// The refresh of git state is a request on the same store. The core answers
    /// when it has started the refresh, so the answer is there while the lookup is
    /// still held, and a terminal action made on the same link meanwhile is answered
    /// too: it does not wait behind the refresh. What the refresh finds arrives as
    /// state.
    @Test func aRefreshOfGitIsAnsweredAtOnceAndHoldsNoOtherAction() async throws {
        let gate = GitGate()
        defer { gate.release() }
        let world = try await world(gitProvider: GatedGitProvider(gate: gate))
        defer { end(world) }
        let workspace = try #require(world.store.workspaces.first)

        try await world.store.refreshGit()
        await controlUntil("the refresh reaching its check") { gate.entries == 1 }
        #expect(world.fixture.dispatcher.isRefreshing)
        #expect(world.store.workspaces.first?.git == nil)

        // With the lookup still held.
        let opened = try await world.actions.openTerminal(workspace)
        #expect(world.store.workspaces.first?.terminals.first?.id == opened.terminal)
        #expect(world.fixture.dispatcher.isRefreshing)
        #expect(gate.entries == 1)

        gate.release()
        await controlUntil("the git state arriving") { world.store.workspaces.first?.git?.ahead == 4 }
        #expect(world.store.workspaces == ControlStateEncoder.workspaces(from: world.fixture.store))
        #expect(world.fixture.store.lastError == nil)
        #expect(world.window.failures.isEmpty)
        await controlUntil("the refresh ending") { !world.fixture.dispatcher.isRefreshing }
    }

    /// With the core gone an action fails at once, as a `connection-lost` the alert
    /// shows: the local section never fails silently.
    @Test func withTheCoreGoneAnActionFailsWithAReason() async throws {
        let world = try await world()
        defer { end(world) }
        let workspace = try #require(world.store.workspaces.first)
        world.fixture.server.stop()
        await controlUntil("the store noticing") { world.store.state != .connected }
        world.store.stop()

        await #expect(throws: ControlError.self) { _ = try await world.actions.openTerminal(workspace) }
        #expect(world.window.failures.first?.error?.code == "connection-lost")
        #expect(world.window.shown.isEmpty)
    }
}

/// What the local section's actions mean for the pane (`showingLocally`): the rules
/// the section had while its actions called `ProjectStore`, now carried out by the
/// window because the channel shows nothing.
@MainActor
@Suite struct LocalShowingTests {
    private final class Pane {
        var events: [String] = []
        var failing = false
        var busy = false
    }

    private let workspace = Workspace(id: UUID(), name: "demo", terminals: [])

    private func row(session: String, running: Bool) -> TerminalRow {
        TerminalRow(id: UUID(), session: session, label: "Terminal 1", kind: RowKind.terminal,
                    running: running, exited: false, needsAttention: false)
    }

    /// A tap while the section is busy touches nothing: its `activate` would not be
    /// sent, so nothing is uncovered and nothing is shown for it, for a row with a
    /// running session and for one without.
    @Test func aTapWhileTheSectionIsBusyTouchesNothing() async {
        for tapped in [row(session: "sess-old", running: true), row(session: "", running: false)] {
            let pane = Pane()
            pane.busy = true
            await #expect(throws: SectionActionFailure.busy) {
                _ = try await actions(pane).activate(tapped, workspace)
            }
            #expect(pane.events.isEmpty)
        }
    }

    /// The same on a real local store with an action under way: no request is sent
    /// for the tap, nothing is reported, and the window is left alone.
    @Test func aTapWhileAnActionIsAwaitedSendsNothingAndMovesNothing() async throws {
        let served = ServedStore()
        await served.connect()
        let busy = SectionBusy()
        let pane = Pane()
        let actions = SectionActions.local(
            on: served.store, busy: busy,
            failed: { _, _ in pane.events.append("failed") },
            uncover: { pane.events.append("uncover") },
            show: { pane.events.append("show \($0)") })
        let tapped = row(session: "sess-old", running: true)

        let closing = Task { try await actions.close(tapped, workspace) }
        let request = await served.request(1)
        #expect(busy.isBusy)
        await #expect(throws: SectionActionFailure.busy) { _ = try await actions.activate(tapped, workspace) }
        #expect(pane.events.isEmpty)
        #expect(served.requests.count == 1)

        served.answer(request)
        try await closing.value
        served.store.stop()
    }

    /// Two callers wait for the section to be idle and then activate, as two tapped
    /// notifications do. When the action they waited for ends, the first to run
    /// claims the section in the same turn, so the second finds it busy and waits
    /// again: both activations are sent, one after the other, and neither is thrown
    /// out as `busy`.
    @Test func twoThatWaitedForTheSameActionAreBothSentOneAfterTheOther() async throws {
        let served = ServedStore()
        await served.connect()
        let busy = SectionBusy()
        let pane = Pane()
        let actions = SectionActions.local(
            on: served.store, busy: busy,
            failed: { _, _ in pane.events.append("failed") },
            uncover: {}, show: { _ in })
        let first = row(session: "", running: false)
        let second = row(session: "", running: false)
        let workspace = workspace

        let closing = Task { try await actions.close(first, workspace) }
        let close = await served.request(1)
        #expect(busy.isBusy)
        let taps = [first, second].map { tapped in
            Task { @MainActor () -> String in
                await busy.whenIdle()
                return try await actions.activate(tapped, workspace)
            }
        }
        // Both are parked behind the close before it is answered.
        await Task { @MainActor in }.value
        #expect(served.requests.count == 1)

        served.answer(close)
        try await closing.value
        var activation = await served.request(2)
        #expect(activation?.method == ControlMethod.terminalActivate)
        // The other one waits for this one: no third request yet.
        #expect(served.requests.count == 2)
        served.answer(activation, #"{"session":"sess-1"}"#)
        activation = await served.request(3)
        #expect(activation?.method == ControlMethod.terminalActivate)
        served.answer(activation, #"{"session":"sess-2"}"#)

        var sessions: [String] = []
        for tap in taps { sessions.append(try await tap.value) }
        #expect(sessions.sorted() == ["sess-1", "sess-2"])
        let asked = Set(served.requests.dropFirst().map(\.params))
        #expect(asked == [#"{"terminal":"\#(first.id.uuidString)"}"#, #"{"terminal":"\#(second.id.uuidString)"}"#])
        #expect(pane.events.isEmpty)
        #expect(!busy.isBusy)
        served.store.stop()
    }

    private func actions(_ pane: Pane) -> SectionActions {
        @MainActor func made(_ event: String) throws {
            pane.events.append(event)
            if pane.failing { throw ControlError(code: "failed", message: "no") }
        }
        let six = SectionActions(
            openTerminal: { _ in try made("openTerminal"); return TerminalOpenResult(terminal: UUID(), session: "sess-opened") },
            openClaude: { _ in try made("openClaude"); return TerminalOpenResult(terminal: UUID(), session: "sess-agent") },
            activate: { _, _ in try made("activate"); return "sess-answered" },
            restart: { _, _ in try made("restart"); return "sess-restarted" },
            stop: { _, _ in try made("stop") },
            close: { _, _ in try made("close") })
        return six.showingLocally(isBusy: { pane.busy },
                                  uncover: { pane.events.append("uncover") },
                                  show: { pane.events.append("show \($0)") })
    }

    /// A row with a running session: whatever covers the terminal goes and the row
    /// is in the pane before anything is asked, and the answer's session is shown.
    @Test func aRunningRowIsUncoveredAndShownBeforeItIsActivated() async throws {
        let pane = Pane()
        let session = try await actions(pane).activate(row(session: "sess-old", running: true), workspace)
        #expect(session == "sess-answered")
        #expect(pane.events == ["uncover", "show sess-old", "activate", "show sess-answered"])
    }

    /// A row with nothing to show yet is uncovered at once all the same, and shown
    /// when its activation has answered.
    @Test func aRowThatIsNotRunningIsShownWhenItsActivationAnswers() async throws {
        for stopped in [row(session: "", running: false), row(session: "sess-dead", running: false)] {
            let pane = Pane()
            _ = try await actions(pane).activate(stopped, workspace)
            #expect(pane.events == ["uncover", "activate", "show sess-answered"])
        }
    }

    /// A failed activation still uncovered the terminal, as a click always did, and
    /// shows nothing more.
    @Test func aFailedActivationShowsNothingAfterIt() async {
        let pane = Pane()
        pane.failing = true
        await #expect(throws: ControlError.self) {
            _ = try await actions(pane).activate(row(session: "", running: false), workspace)
        }
        #expect(pane.events == ["uncover", "activate"])
    }

    @Test func anOpenShowsTheSessionItsAnswerNames() async throws {
        let pane = Pane()
        _ = try await actions(pane).openTerminal(workspace)
        _ = try await actions(pane).openClaude(workspace)
        #expect(pane.events == ["openTerminal", "show sess-opened", "openClaude", "show sess-agent"])
    }

    /// A restart ends with the pane on the restarted row, whichever terminal it had:
    /// what a local restart always did.
    @Test func aRestartShowsTheRowsNewSession() async throws {
        let pane = Pane()
        let session = try await actions(pane).restart(row(session: "sess-old", running: true), workspace)
        #expect(session == "sess-restarted")
        #expect(pane.events == ["restart", "show sess-restarted"])
    }

    @Test func aFailedOpenOrRestartShowsNothing() async {
        let pane = Pane()
        pane.failing = true
        await #expect(throws: ControlError.self) { _ = try await actions(pane).openTerminal(workspace) }
        await #expect(throws: ControlError.self) {
            _ = try await actions(pane).restart(row(session: "sess-old", running: true), workspace)
        }
        #expect(pane.events == ["openTerminal", "restart"])
    }

    /// What the pane shows after a close is not the window's choice yet.
    @Test func aStopAndACloseShowNothing() async throws {
        let pane = Pane()
        let shown = row(session: "sess-old", running: true)
        try await actions(pane).stop(shown, workspace)
        try await actions(pane).close(shown, workspace)
        #expect(pane.events == ["stop", "close"])
    }
}

/// The two ways a local row is reached from outside its card.
@Suite struct LocalRowsTests {
    private let first = TerminalRow(id: UUID(), session: "sess-A", label: "Terminal 1", kind: RowKind.terminal,
                                    running: true, exited: false, needsAttention: false)
    private let unopened = TerminalRow(id: UUID(), session: "", label: "declared", kind: RowKind.terminal,
                                       running: false, exited: false, needsAttention: false)
    private let second = TerminalRow(id: UUID(), session: "sess-B", label: "Claude 1", kind: RowKind.claude,
                                     running: false, exited: true, needsAttention: false)

    private var workspaces: [Workspace] {
        [Workspace(id: UUID(), name: "one", terminals: [first, unopened]),
         Workspace(id: UUID(), name: "two", terminals: [second])]
    }

    /// The stopped screen names a session, and the channel a row.
    @Test func aSessionFindsItsRowAndItsWorkspace() {
        let found = LocalRows.find(session: "sess-B", in: workspaces)
        #expect(found?.row == second)
        #expect(found?.workspace.name == "two")
        #expect(LocalRows.find(session: "sess-A", in: workspaces)?.row == first)
    }

    @Test func aSessionNoRowHasFindsNothing() {
        #expect(LocalRows.find(session: "sess-gone", in: workspaces) == nil)
        // Every row that was never started has the empty session: it names none.
        #expect(LocalRows.find(session: "", in: workspaces) == nil)
        #expect(LocalRows.find(session: "sess-A", in: []) == nil)
    }

    /// A row no state has carried yet is activated first and shown after.
    @Test func aRowNotSeenYetIsActivatedBeforeItIsShown() {
        let id = UUID()
        let workspace = UUID()
        let unseen = LocalRows.unseen(id, workspace: workspace, name: "one")
        #expect(unseen.row.id == id)
        #expect(unseen.workspace.id == workspace)
        #expect(RowTap.rule(for: unseen.row) == .activateThenShow)
    }

    /// What the stopped screen's Restart says when its session is no row's.
    @Test func aRestartOfASessionWithNoRowSaysSo() {
        let alert = ActionAlert.failed(.restart, on: nil, error: LocalRows.noRow)
        #expect(alert?.title == "Could not restart the terminal")
        #expect(alert?.message == LocalRows.noRow.message)
    }
}

/// What the local section draws out of its store's state.
@Suite struct LocalSectionShownTests {
    private func workspace(_ name: String) -> Workspace {
        Workspace(id: UUID(), name: name, terminals: [])
    }

    /// No status line while connecting: the section is empty until its first state.
    @Test func aConnectingLocalStoreHasNoLine() {
        #expect(WorkspaceSectionView.localStatusText(.connecting) == nil)
        #expect(WorkspaceSectionView.localStatusText(.connected) == nil)
    }

    /// Every other state is said, in a remote section's words where they fit.
    @Test func everyOtherStateOfTheLocalStoreHasALine() {
        #expect(WorkspaceSectionView.localStatusText(.unreachable)
                == WorkspaceSectionView.statusText(.unreachable, name: "Studio"))
        #expect(WorkspaceSectionView.localStatusText(.unreachable) == "Unreachable. Retrying…")
        #expect(WorkspaceSectionView.localStatusText(.unauthorized) != nil)
        let incompatible = WorkspaceSectionView.localStatusText(.incompatible(server: 2, client: 1))
        #expect(incompatible == "Incompatible: Wietty's core speaks version 2 of the control channel, "
                + "and this window version 1. Quit Wietty and open it again.")
    }

    /// With no group active the section draws the state as it was served, in its
    /// order, which is the order a drag gave the workspaces.
    @Test func withNoGroupEveryWorkspaceIsDrawnInTheServedOrder() {
        let served = [workspace("c"), workspace("a"), workspace("b")]
        #expect(LocalSection.shown(served, visible: nil) == served)
    }

    @Test func aGroupHidesTheOthersAndKeepsTheOrder() {
        let served = [workspace("c"), workspace("a"), workspace("b")]
        let visible: Set<UUID> = [served[2].id, served[0].id]
        #expect(LocalSection.shown(served, visible: visible).map(\.name) == ["c", "b"])
        #expect(LocalSection.shown(served, visible: []).isEmpty)
    }

    /// The ids a group shows are the ones `WorkspaceGroupMenu.visible` shows, and
    /// "All" is no filter at all.
    @Test @MainActor func theGroupFilterIsHandedOverAsIds() {
        let group = UUID()
        var filed = Project(url: URL(fileURLWithPath: "/tmp/filed"))
        filed.groupId = group
        let loose = Project(url: URL(fileURLWithPath: "/tmp/loose"))
        #expect(WorkspaceGroupMenu.visibleIds([filed, loose], selected: nil) == nil)
        #expect(WorkspaceGroupMenu.visibleIds([filed, loose], selected: group) == [filed.id])
        #expect(WorkspaceGroupMenu.visibleIds([filed, loose], selected: UUID()) == [])
    }
}
