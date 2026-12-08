import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

extension SectionActions {
    /// The nine requests the control channel has a method for, and no other action:
    /// what every section has. Each answers at once.
    @MainActor
    static func requestsOnly() -> SectionActions {
        SectionActions(
            openClaude: { _ in TerminalOpenResult(terminal: UUID(), session: "s") },
            openTerminal: { _ in TerminalOpenResult(terminal: UUID(), session: "s") },
            openAgent: { _, _, _ in TerminalOpenResult(terminal: UUID(), session: "s") },
            activate: { row, _ in row.session },
            restart: { row, _ in row.session },
            stop: { _, _ in },
            close: { _, _ in },
            rename: { _, _, _ in },
            sendText: { _, _, _ in })
    }

    /// Every action there is, which is what the local section has.
    @MainActor
    static func everything() -> SectionActions {
        var actions = requestsOnly()
        actions.askRename = { _, _ in }
        actions.askAgentArguments = { _, _ in }
        actions.addWorkspace = {}
        actions.config = ConfigActions.noop
        actions.renameWorkspace = { _ in }
        actions.removeWorkspace = { _ in }
        actions.resetWorkspaceName = { _ in }
        actions.setWorkspaceGroup = { _, _ in }
        actions.askNewGroup = { _ in }
        actions.moveWorkspace = { _, _ in }
        actions.toggleWorkspaceCollapsed = { _ in }
        actions.jobs = JobActions.noop
        return actions
    }
}

extension ConfigActions {
    /// Actions that do nothing, with an Edit workspace….
    @MainActor
    static var noop: ConfigActions {
        ConfigActions(edit: { _ in }, enableSync: { _ in }, apply: { _ in }, askApproval: { _ in })
    }
}

extension JobActions {
    /// Actions that do nothing, for a card that is only drawn.
    @MainActor
    static var noop: JobActions {
        JobActions(start: { _ in }, stop: { _ in }, restart: { _ in }, kill: { _ in },
                   clearLog: { _ in }, runAllTests: { _ in }, openLog: { _ in })
    }
}

/// Whether a section is busy, and what a second press does meanwhile.
@MainActor
@Suite struct SectionBusyTests {
    /// Something a test lets through when it chooses.
    @MainActor private final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var arrived = 0

        func pass() async {
            arrived += 1
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            let all = waiting
            waiting = []
            all.forEach { $0.resume() }
        }
    }

    private struct Boom: Error {}

    @Test func aSectionIsBusyUntilItsActionAnswers() async throws {
        let busy = SectionBusy()
        let gate = Gate()
        #expect(!busy.isBusy)
        let first = Task { try await busy.run { await gate.pass(); return "done" } }
        await controlUntil("the action starting") { gate.arrived == 1 }
        #expect(busy.isBusy)
        gate.open()
        #expect(try await first.value == "done")
        #expect(!busy.isBusy)
    }

    /// The second press is not started, not queued: its work never runs.
    @Test func aSecondPressWhileOneIsAwaitedDoesNothing() async throws {
        let busy = SectionBusy()
        let gate = Gate()
        let first = Task { try await busy.run { await gate.pass() } }
        await controlUntil("the action starting") { gate.arrived == 1 }

        var ran = false
        await #expect(throws: SectionActionFailure.busy) {
            try await busy.run { ran = true }
        }
        #expect(!ran)
        // The refused press did not end the first one's hold.
        #expect(busy.isBusy)

        gate.open()
        try await first.value
        #expect(!busy.isBusy)
        try await busy.run { ran = true }
        #expect(ran)
    }

    /// `whenIdle` returns at once on a section that is not busy, and otherwise when
    /// the action under way has ended. What a tapped notification waits with.
    @Test func whoWaitsForAnIdleSectionIsLetGoWhenTheActionEnds() async throws {
        let busy = SectionBusy()
        await busy.whenIdle()

        let gate = ControlOpenGate()
        let action = Task { try await busy.run { await gate.passThrough() } }
        await controlUntil("the action being under way") { gate.entered == 1 }
        var order: [String] = []
        let waiting = Task { @MainActor in
            await busy.whenIdle()
            order.append("idle, busy: \(busy.isBusy)")
        }
        // The waiter is parked behind the action: let it get that far.
        await Task { @MainActor in }.value
        #expect(order.isEmpty)

        order.append("released")
        gate.release()
        try await action.value
        await waiting.value
        #expect(order == ["released", "idle, busy: false"])
    }

    @Test func aThrownErrorEndsTheBusyState() async {
        let busy = SectionBusy()
        await #expect(throws: Boom.self) {
            try await busy.run { throw Boom() }
        }
        #expect(!busy.isBusy)
    }

    /// Reconnect under an action marks that action, and the mark lasts until the
    /// next action starts, so whoever reports the failure can still read it. With
    /// no action under way there is nothing to mark.
    @Test func anActionUnderWayCanBeMarkedAbandoned() async throws {
        let busy = SectionBusy()
        busy.abandon()
        #expect(!busy.abandoned)

        let gate = Gate()
        let first = Task { try await busy.run { await gate.pass() } }
        await controlUntil("the action starting") { gate.arrived == 1 }
        busy.abandon()
        #expect(busy.abandoned)
        gate.open()
        try await first.value
        #expect(busy.abandoned)

        try await busy.run {}
        #expect(!busy.abandoned)
    }

    /// One state per connection there is, the same one each time it is asked for, so
    /// a section drawn again and the pane's stopped screen see one section's state.
    /// Asking makes none.
    @Test func eachConnectionThereIsHasItsOwnState() throws {
        let states = SectionBusyStates()
        let a = UUID(), b = UUID()
        #expect(states.state(for: a) == nil)
        states.keep([a, b])
        let first = try #require(states.state(for: a))
        #expect(states.state(for: a) === first)
        #expect(states.state(for: b) !== first)
        // Told of the same connections again, each keeps its state.
        states.keep([b, a])
        #expect(states.state(for: a) === first)
    }

    /// A connection that went has no state any more, and one added again starts
    /// with a new one.
    @Test func aConnectionThatWentIsForgotten() throws {
        let states = SectionBusyStates()
        let a = UUID(), b = UUID()
        states.keep([a, b])
        let first = try #require(states.state(for: a))
        states.keep([b])
        #expect(states.state(for: a) == nil)
        #expect(states.state(for: b) != nil)
        states.keep([a, b])
        #expect(try #require(states.state(for: a)) !== first)
    }
}

/// Whether the row an awaited action answered for is put in the pane.
@Suite struct RemoteActivationTests {
    private let connection = UUID()

    private let a = UUID()
    private let b = UUID()

    private func remote(_ terminal: UUID = UUID()) -> PaneSelection {
        .row(RowAddress(source: .connection(connection), terminal: terminal))
    }

    /// The pane shows what it showed at the tap: the answer is shown, whatever that
    /// was (a local terminal, another remote row, settings, nothing).
    @Test func anUnchangedPaneShowsTheAnswer() {
        for selection in [PaneSelection.none, .local(a), remote(), .settings] {
            #expect(RemoteActivation.shows(before: selection, now: selection, storeIsCurrent: true))
        }
    }

    /// The user selected something else while the answer was awaited, and the pane
    /// stays where they put it.
    @Test func aPaneTheUserMovedIsLeftAlone() {
        #expect(!RemoteActivation.shows(before: .local(a), now: .local(b), storeIsCurrent: true))
        #expect(!RemoteActivation.shows(before: remote(), now: .local(b), storeIsCurrent: true))
        #expect(!RemoteActivation.shows(before: remote(), now: remote(), storeIsCurrent: true))
        #expect(!RemoteActivation.shows(before: .none, now: remote(), storeIsCurrent: true))
        #expect(!RemoteActivation.shows(before: .local(a), now: .settings, storeIsCurrent: true))
    }

    /// A row of this Mac that was restarted while the answer was awaited is the same
    /// selection: it names the row, not the session the row had.
    @Test func aLocalRowIsTheSamePaneThroughARestart() {
        #expect(RemoteActivation.shows(before: .local(a), now: .local(a), storeIsCurrent: true))
    }

    /// The connection was removed, or edited and given another store, while the
    /// answer was awaited: nothing of it is shown.
    @Test func aConnectionThatWentOrWasReplacedShowsNothing() {
        #expect(!RemoteActivation.shows(before: .local(a), now: .local(a), storeIsCurrent: false))
        #expect(!RemoteActivation.shows(before: .none, now: .none, storeIsCurrent: false))
    }
}

/// What three of a section's actions mean for the pane (`SectionActions.selecting`):
/// a tap on a row, in its two kinds, and an open.
///
/// Every rule is asserted for a section of another Mac and for this Mac's own: it
/// is one function for both, and the only thing that differs is the source of the
/// row it hands to `show`.
@MainActor
@Suite struct SectionSelectingTests {
    nonisolated static let sources: [SectionSource] = [.connection(UUID()), .local]
    /// What the pane shows before anything is done: another row of this Mac.
    nonisolated static let shown = UUID()
    nonisolated static let other = UUID()

    /// The pane of the test, and what happened in which order.
    private final class Pane {
        var selection: PaneSelection = .local(SectionSelectingTests.shown)
        var busy = false
        var storeIsCurrent = true
        var events: [String] = []
        /// Run inside the six's action, while its answer is awaited.
        var whileAwaited: () -> Void = {}
        var failing = false
    }

    private let workspace = Workspace(id: UUID(), name: "demo", terminals: [])
    private let opened = UUID()

    private func address(_ terminal: UUID, _ source: SectionSource) -> RowAddress {
        RowAddress(source: source, terminal: terminal)
    }

    private func row(session: String, running: Bool) -> TerminalRow {
        TerminalRow(id: UUID(), session: session, label: "Terminal 1", kind: RowKind.terminal,
                    running: running, exited: false, needsAttention: false)
    }

    private func actions(_ pane: Pane, _ source: SectionSource) -> SectionActions {
        @MainActor func made(_ event: String) throws {
            pane.events.append(event)
            pane.whileAwaited()
            if pane.failing { throw ControlError(code: "failed", message: "no") }
        }
        let opened = opened
        let requests = SectionActions(
            openClaude: { _ in try made("openClaude"); return TerminalOpenResult(terminal: opened, session: "s") },
            openTerminal: { _ in try made("openTerminal"); return TerminalOpenResult(terminal: opened, session: "s") },
            openAgent: { _, _, _ in try made("openAgent"); return TerminalOpenResult(terminal: opened, session: "s") },
            activate: { _, _ in try made("activate"); return "sess-new" },
            restart: { _, _ in try made("restart"); return "sess-new" },
            stop: { _, _ in try made("stop") },
            close: { _, _ in try made("close") },
            rename: { _, _, _ in try made("rename") },
            sendText: { _, _, _ in try made("sendText") })
        return requests.selecting(in: source,
                             isBusy: { pane.busy },
                             selection: { pane.selection },
                             storeIsCurrent: { pane.storeIsCurrent },
                             show: { row in
                                 pane.events.append("show")
                                 pane.selection = .row(row)
                             })
    }

    // MARK: The tap rule

    @Test func whichKindOfTapARowGets() {
        #expect(RowTap.rule(for: row(session: "s", running: true)) == .showThenActivate)
        #expect(RowTap.rule(for: row(session: "s", running: false)) == .activateThenShow)
        #expect(RowTap.rule(for: row(session: "", running: false)) == .activateThenShow)
        // Not a state the server sends, and nothing to show in any case.
        #expect(RowTap.rule(for: row(session: "", running: true)) == .activateThenShow)
    }

    /// A row with a running session is in the pane before `activate` is sent: its
    /// answer is not needed to show it.
    @Test(arguments: SectionSelectingTests.sources)
    func aRunningRowIsShownAtOnceAndActivatedAfter(_ source: SectionSource) async throws {
        let pane = Pane()
        let tapped = row(session: "sess-R", running: true)
        var shownWhenSent: PaneSelection?
        pane.whileAwaited = { shownWhenSent = pane.selection }
        let session = try await actions(pane, source).activate(tapped, workspace)
        #expect(pane.events == ["show", "activate"])
        #expect(shownWhenSent == .row(address(tapped.id, source)))
        #expect(pane.selection == .row(address(tapped.id, source)))
        #expect(session == "sess-new")
    }

    /// The activation of a row that was shown at once fails: the error is thrown on,
    /// for the alert, and the row stays selected, since it has a session to show.
    @Test(arguments: SectionSelectingTests.sources)
    func aRunningRowStaysSelectedWhenItsActivationFails(_ source: SectionSource) async {
        let pane = Pane()
        pane.failing = true
        let tapped = row(session: "sess-R", running: true)
        await #expect(throws: ControlError.self) { _ = try await actions(pane, source).activate(tapped, workspace) }
        #expect(pane.selection == .row(address(tapped.id, source)))
    }

    /// A row without a running session has nothing to show, so `activate` is awaited
    /// and the row is selected when it has answered.
    @Test(arguments: SectionSelectingTests.sources)
    func aRowThatIsNotRunningIsActivatedFirstAndShownAfter(_ source: SectionSource) async throws {
        let pane = Pane()
        let tapped = row(session: "", running: false)
        var shownWhileAwaited: PaneSelection?
        pane.whileAwaited = { shownWhileAwaited = pane.selection }
        _ = try await actions(pane, source).activate(tapped, workspace)
        #expect(pane.events == ["activate", "show"])
        #expect(shownWhileAwaited == .local(Self.shown))
        #expect(pane.selection == .row(address(tapped.id, source)))
    }

    /// The user selected something else while the activation was awaited: the pane
    /// stays where they put it.
    @Test(arguments: SectionSelectingTests.sources)
    func aRowActivatedFirstIsNotShownWhenTheUserMovedOn(_ source: SectionSource) async throws {
        let pane = Pane()
        pane.whileAwaited = { pane.selection = .settings }
        _ = try await actions(pane, source).activate(row(session: "", running: false), workspace)
        #expect(pane.events == ["activate"])
        #expect(pane.selection == .settings)
    }

    @Test(arguments: SectionSelectingTests.sources)
    func aRowActivatedFirstIsNotShownWhenItsStoreWasReplaced(_ source: SectionSource) async throws {
        let pane = Pane()
        pane.whileAwaited = { pane.storeIsCurrent = false }
        _ = try await actions(pane, source).activate(row(session: "", running: false), workspace)
        #expect(pane.selection == .local(Self.shown))
    }

    /// A failed activation of a row with nothing to show selects nothing.
    @Test(arguments: SectionSelectingTests.sources)
    func aRowWhoseAwaitedActivationFailsIsNotShown(_ source: SectionSource) async {
        let pane = Pane()
        pane.failing = true
        await #expect(throws: ControlError.self) {
            _ = try await actions(pane, source).activate(row(session: "", running: false), workspace)
        }
        #expect(pane.selection == .local(Self.shown))
    }

    /// A tap while the section is busy touches nothing: its `activate` would not be
    /// sent, so nothing is shown for it, for a row with a running session and for
    /// one without.
    @Test(arguments: SectionSelectingTests.sources)
    func aTapWhileTheSectionIsBusyTouchesNothing(_ source: SectionSource) async {
        for tapped in [row(session: "sess-R", running: true), row(session: "", running: false)] {
            let pane = Pane()
            pane.busy = true
            await #expect(throws: SectionActionFailure.busy) {
                _ = try await actions(pane, source).activate(tapped, workspace)
            }
            #expect(pane.events.isEmpty)
            #expect(pane.selection == .local(Self.shown))
        }
    }

    // MARK: An open

    /// The row the answer names is selected, for a terminal and for an agent.
    @Test(arguments: SectionSelectingTests.sources)
    func anOpenSelectsTheRowItsAnswerNames(_ source: SectionSource) async throws {
        for open in [\SectionActions.openTerminal, \SectionActions.openClaude] {
            let pane = Pane()
            let result = try await actions(pane, source)[keyPath: open](workspace)
            #expect(result.terminal == opened)
            #expect(pane.events.last == "show")
            #expect(pane.selection == .row(address(opened, source)))
        }
    }

    /// An agent's open is an open: its answer's row is selected, and not when the
    /// user moved on or the store was replaced meanwhile.
    @Test(arguments: SectionSelectingTests.sources)
    func anAgentOpenSelectsTheRowItsAnswerNames(_ source: SectionSource) async throws {
        let agent = Agent(id: UUID(), name: "Codex", command: "codex", defaultArguments: "")
        let pane = Pane()
        let result = try await actions(pane, source).openAgent(agent, "--x", workspace)
        #expect(result.terminal == opened)
        #expect(pane.events == ["openAgent", "show"])
        #expect(pane.selection == .row(address(opened, source)))

        let moved = Pane()
        moved.whileAwaited = { moved.selection = .local(Self.other) }
        _ = try await actions(moved, source).openAgent(agent, nil, workspace)
        #expect(moved.selection == .local(Self.other))

        let replaced = Pane()
        replaced.whileAwaited = { replaced.storeIsCurrent = false }
        _ = try await actions(replaced, source).openAgent(agent, nil, workspace)
        #expect(replaced.selection == .local(Self.shown))

        let failing = Pane()
        failing.failing = true
        await #expect(throws: ControlError.self) { _ = try await actions(failing, source).openAgent(agent, nil, workspace) }
        #expect(failing.selection == .local(Self.shown))
    }

    @Test(arguments: SectionSelectingTests.sources)
    func anOpenSelectsNothingWhenTheUserMovedOn(_ source: SectionSource) async throws {
        for open in [\SectionActions.openTerminal, \SectionActions.openClaude] {
            let pane = Pane()
            pane.whileAwaited = { pane.selection = .local(Self.other) }
            _ = try await actions(pane, source)[keyPath: open](workspace)
            #expect(pane.selection == .local(Self.other))
        }
    }

    @Test(arguments: SectionSelectingTests.sources)
    func anOpenSelectsNothingWhenItsStoreWasReplaced(_ source: SectionSource) async throws {
        let pane = Pane()
        pane.whileAwaited = { pane.storeIsCurrent = false }
        _ = try await actions(pane, source).openTerminal(workspace)
        #expect(pane.selection == .local(Self.shown))
    }

    @Test(arguments: SectionSelectingTests.sources)
    func aFailedOpenSelectsNothing(_ source: SectionSource) async {
        let pane = Pane()
        pane.failing = true
        await #expect(throws: ControlError.self) { _ = try await actions(pane, source).openTerminal(workspace) }
        #expect(pane.selection == .local(Self.shown))
    }

    // MARK: The other three

    /// A restart, a stop and a close select nothing: the selection names the row, and
    /// what became of the row is read from the section's state.
    @Test(arguments: SectionSelectingTests.sources)
    func aRestartAStopAndACloseSelectNothing(_ source: SectionSource) async throws {
        let pane = Pane()
        let acted = row(session: "sess-R", running: true)
        let section = actions(pane, source)
        _ = try await section.restart(acted, workspace)
        try await section.stop(acted, workspace)
        try await section.close(acted, workspace)
        #expect(pane.events == ["restart", "stop", "close"])
        #expect(pane.selection == .local(Self.shown))
    }
}

/// Which row an awaited action is for (`SectionBusy.actingOn`), which is what the
/// pane reads to know that the row it shows is being acted on by this window.
@MainActor
@Suite struct SectionActingOnTests {
    private let workspace = Workspace(id: UUID(), name: "demo", terminals: [])
    private let row = TerminalRow(id: UUID(), session: "sess-old", label: "Terminal 1",
                                  kind: RowKind.terminal, running: true, exited: false,
                                  needsAttention: false)

    /// A restart, a close, a stop and an activation name their row for as long as
    /// they are awaited, and nothing after, whether they succeed or fail.
    @Test func anActionOnARowNamesItWhileItIsAwaited() async throws {
        let served = ServedStore()
        await served.connect()
        let busy = SectionBusy()
        let actions = SectionActions.requests(on: served.store, busy: busy) { _, _ in }
        let row = row
        let workspace = workspace
        let made: [(String, @MainActor () async throws -> Void)] = [
            (#"{"session":"s"}"#, { _ = try await actions.restart(row, workspace) }),
            (#"{"session":"s"}"#, { _ = try await actions.activate(row, workspace) }),
            ("{}", { try await actions.stop(row, workspace) }),
            ("{}", { try await actions.close(row, workspace) }),
        ]
        #expect(busy.actingOn == nil)
        for (index, (answer, action)) in made.enumerated() {
            let running = Task { try await action() }
            let request = await served.request(index + 1)
            #expect(busy.isBusy)
            #expect(busy.actingOn == row.id)
            served.answer(request, answer)
            try await running.value
            #expect(!busy.isBusy)
            #expect(busy.actingOn == nil)
        }
        served.store.stop()
        // With the store stopped the action fails, and still names nothing after.
        await #expect(throws: ControlError.self) { _ = try await actions.restart(row, workspace) }
        #expect(busy.actingOn == nil)
    }

    /// An open is for no row, so a row on screen is not in transit for it.
    @Test func anOpenNamesNoRow() async throws {
        let served = ServedStore()
        await served.connect()
        let busy = SectionBusy()
        let actions = SectionActions.requests(on: served.store, busy: busy) { _, _ in }
        let workspace = workspace
        let opening = Task { try await actions.openTerminal(workspace) }
        let request = await served.request(1)
        #expect(busy.isBusy)
        #expect(busy.actingOn == nil)
        served.answer(request, #"{"terminal":"\#(UUID().uuidString)","session":"s"}"#)
        _ = try await opening.value
        served.store.stop()
    }
}

/// What a section of another Mac can do: the six actions of its `WorkspaceStore`,
/// against the package's real store on a link the test serves.
@MainActor
@Suite struct SectionActionsTests {
    /// What `failed` was called with.
    private final class Failures {
        var all: [(action: SectionAction, error: ControlError?)] = []
    }

    private let workspace = Workspace(id: UUID(), name: "demo", terminals: [])
    private let row = TerminalRow(id: UUID(), session: "sess-old", label: "Terminal 1",
                                  kind: RowKind.terminal, running: true, exited: false,
                                  needsAttention: false)

    private func section() async -> (ServedStore, SectionBusy, Failures, SectionActions) {
        let served = ServedStore()
        await served.connect()
        let busy = SectionBusy()
        let failures = Failures()
        let actions = SectionActions.requests(on: served.store, busy: busy) { action, error in
            failures.all.append((action, error as? ControlError))
        }
        return (served, busy, failures, actions)
    }

    // MARK: What is offered

    /// Every section has the nine requests, and none of the other actions: the
    /// window's dialogs and the local section's own are set on top of them.
    @Test func everySectionHasTheNineRequests() async {
        let (served, _, _, actions) = await section()
        #expect(actions.offered.allSatisfy { !$0 })
        served.store.stop()
    }

    /// A row of another Mac offers "Rename" once the window sets its dialog, and
    /// never "Remove".
    @Test func aRemoteRowOffersRename() async {
        let (served, _, _, plain) = await section()
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: plain) == [.copyId, .close])
        var actions = plain
        actions.askRename = { _, _ in }
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: actions) == [.rename, .copyId, .close])
        #expect(TerminalRowMenu.items(kind: RowKind.claude, actions: actions) == [.copyId, .close])
        served.store.stop()
    }

    /// A card of another Mac offers that Mac's agents, from its store's list, and
    /// Claude by name only where that list is empty.
    @Test func aRemoteCardOffersTheOtherMacsAgents() async {
        let (served, _, _, plain) = await section()
        let codex = Agent(id: UUID(), name: "Codex", command: "codex", defaultArguments: "")
        #expect(WorkspaceMenu.items(actions: plain, agents: [codex], config: nil)
            == [.addTerminal, .addAgent])
        var actions = plain
        actions.askAgentArguments = { _, _ in }
        #expect(WorkspaceMenu.items(actions: actions, agents: [codex], config: nil)
            == [.addTerminal, .addAgent, .addAgentWithArgs])
        #expect(WorkspaceMenu.items(actions: actions, agents: [], config: nil)
            == [.addTerminal, .addClaude])
        served.store.stop()
    }

    // MARK: What each action asks for

    /// Each of the six is one request, naming its row or its workspace by id.
    @Test func eachActionIsOneRequestThatNamesItsTargetById() async throws {
        let (served, busy, failures, actions) = await section()
        let terminal = #"{"terminal":"\#(row.id.uuidString)"}"#
        let opened = UUID()
        let answer = #"{"session":"sess-new","terminal":"\#(opened.uuidString)"}"#

        let terminalOpened = Task { try await actions.openTerminal(workspace) }
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.terminalOpen)
        #expect(request?.params == #"{"kind":"terminal","workspace":"\#(workspace.id.uuidString)"}"#)
        #expect(busy.isBusy)
        served.answer(request, answer)
        #expect(try await terminalOpened.value == TerminalOpenResult(terminal: opened, session: "sess-new"))
        #expect(!busy.isBusy)

        let claudeOpened = Task { try await actions.openClaude(workspace) }
        request = await served.request(2)
        #expect(request?.method == ControlMethod.terminalOpen)
        #expect(request?.params == #"{"kind":"claude","workspace":"\#(workspace.id.uuidString)"}"#)
        served.answer(request, answer)
        #expect(try await claudeOpened.value.session == "sess-new")

        let activated = Task { try await actions.activate(row, workspace) }
        request = await served.request(3)
        #expect(request?.method == ControlMethod.terminalActivate)
        #expect(request?.params == terminal)
        served.answer(request, #"{"session":"sess-live"}"#)
        // The session the server answers, not the one the row carried.
        #expect(try await activated.value == "sess-live")

        let restarted = Task { try await actions.restart(row, workspace) }
        request = await served.request(4)
        #expect(request?.method == ControlMethod.terminalRestart)
        #expect(request?.params == terminal)
        served.answer(request, #"{"session":"sess-2"}"#)
        #expect(try await restarted.value == "sess-2")

        let stopped = Task { try await actions.stop(row, workspace) }
        request = await served.request(5)
        #expect(request?.method == ControlMethod.terminalStop)
        #expect(request?.params == terminal)
        served.answer(request)
        try await stopped.value

        let closed = Task { try await actions.close(row, workspace) }
        request = await served.request(6)
        #expect(request?.method == ControlMethod.terminalClose)
        #expect(request?.params == terminal)
        served.answer(request)
        try await closed.value

        #expect(failures.all.isEmpty)
        #expect(!busy.isBusy)
        served.store.stop()
    }

    /// Rename, sendText and openAgent are each one request, naming their row or
    /// workspace by id, and each is busy while it is awaited.
    @Test func renameSendTextAndOpenAgentAreOneRequestEach() async throws {
        let (served, busy, failures, actions) = await section()
        let agent = Agent(id: UUID(), name: "Codex", command: "codex", defaultArguments: "--a")
        let opened = UUID()

        let renamed = Task { try await actions.rename(row, workspace, "build") }
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.terminalRename)
        #expect(request?.params == #"{"name":"build","terminal":"\#(row.id.uuidString)"}"#)
        #expect(busy.isBusy)
        #expect(busy.actingOn == row.id)
        served.answer(request)
        try await renamed.value
        #expect(!busy.isBusy)

        let sent = Task { try await actions.sendText(row, workspace, "hello") }
        request = await served.request(2)
        #expect(request?.method == ControlMethod.terminalSend)
        #expect(request?.params == #"{"terminal":"\#(row.id.uuidString)","text":"hello"}"#)
        #expect(busy.isBusy)
        served.answer(request)
        try await sent.value
        #expect(!busy.isBusy)

        let started = Task { try await actions.openAgent(agent, "--b", workspace) }
        request = await served.request(3)
        #expect(request?.method == ControlMethod.terminalOpen)
        #expect(request?.params == #"{"agent":"\#(agent.id.uuidString)","arguments":"--b","kind":"claude","workspace":"\#(workspace.id.uuidString)"}"#)
        #expect(busy.isBusy)
        served.answer(request, #"{"session":"s","terminal":"\#(opened.uuidString)"}"#)
        #expect(try await started.value.terminal == opened)

        // No arguments means the agent's defaults: the key is not sent.
        let plain = Task { try await actions.openAgent(agent, nil, workspace) }
        request = await served.request(4)
        #expect(request?.params == #"{"agent":"\#(agent.id.uuidString)","kind":"claude","workspace":"\#(workspace.id.uuidString)"}"#)
        served.answer(request, #"{"session":"s","terminal":"\#(opened.uuidString)"}"#)
        _ = try await plain.value

        #expect(failures.all.isEmpty)
        served.store.stop()
    }

    /// A thrown error of any of the three is reported once, with its own action.
    @Test func aFailureOfRenameSendTextOrOpenAgentIsReportedOnce() async {
        let (served, busy, failures, actions) = await section()
        let agent = Agent(id: UUID(), name: "Codex", command: "codex", defaultArguments: "")
        let refused = ControlError(code: "not-found", message: "No terminal has that id.")
        let calls: [(SectionAction, @MainActor () async throws -> Void)] = [
            (.rename, { [row, workspace] in try await actions.rename(row, workspace, "x") }),
            (.sendText, { [row, workspace] in try await actions.sendText(row, workspace, "x") }),
            (.openAgent, { [workspace] in _ = try await actions.openAgent(agent, nil, workspace) }),
        ]
        for (index, (action, call)) in calls.enumerated() {
            let running = Task { try await call() }
            served.fail(await served.request(index + 1), refused)
            await #expect(throws: refused) { try await running.value }
            #expect(failures.all.count == index + 1)
            #expect(failures.all.last?.action == action)
            #expect(failures.all.last?.error == refused)
            #expect(!busy.isBusy)
        }
        served.store.stop()
    }

    /// Rename and openAgent are refused while another action is awaited. sendText
    /// instead waits for it to end and is then sent: a template the user picked is
    /// not lost to a refusal that nothing shows.
    @Test func sendTextWaitsForABusySectionAndRenameAndOpenAgentAreRefused() async throws {
        let (served, busy, failures, actions) = await section()
        let agent = Agent(id: UUID(), name: "Codex", command: "codex", defaultArguments: "")
        let closing = Task { try await actions.close(row, workspace) }
        let close = await served.request(1)
        await #expect(throws: SectionActionFailure.busy) { try await actions.rename(row, workspace, "x") }
        await #expect(throws: SectionActionFailure.busy) { _ = try await actions.openAgent(agent, nil, workspace) }

        let sending = Task { try await actions.sendText(row, workspace, "typed") }
        // Nothing sent for it while the close is awaited.
        await Task.yield()
        #expect(served.requests.count == 1)
        served.answer(close)
        try await closing.value
        let send = await served.request(2)
        #expect(send?.method == ControlMethod.terminalSend)
        served.answer(send)
        try await sending.value
        #expect(failures.all.isEmpty)
        #expect(!busy.isBusy)
        served.store.stop()
    }

    // MARK: Busy

    /// The second press sends nothing, reports nothing and throws `busy`, which
    /// nothing shows. This is what holds a second Restart.
    @Test func aSecondPressWhileOneIsAwaitedSendsNothing() async throws {
        let (served, busy, failures, actions) = await section()
        let restarted = Task { try await actions.restart(row, workspace) }
        let request = await served.request(1)
        #expect(busy.isBusy)

        await #expect(throws: SectionActionFailure.busy) {
            _ = try await actions.restart(row, workspace)
        }
        await #expect(throws: SectionActionFailure.busy) {
            try await actions.close(row, workspace)
        }
        #expect(served.requests.count == 1)
        #expect(failures.all.isEmpty)
        #expect(busy.isBusy)

        served.answer(request, #"{"session":"sess-2"}"#)
        #expect(try await restarted.value == "sess-2")
        #expect(!busy.isBusy)
        served.store.stop()
    }

    // MARK: Failures

    /// The server's error is reported once, with the action and the server's own
    /// code and words, and thrown on. The section is free again.
    @Test func aFailureIsReportedOnceWithTheServersWordsAndThrown() async {
        let (served, busy, failures, actions) = await section()
        let refused = ControlError(code: "not-found", message: "No terminal has that id.")
        let closed = Task { try await actions.close(row, workspace) }
        served.fail(await served.request(1), refused)
        await #expect(throws: refused) { try await closed.value }
        #expect(failures.all.count == 1)
        #expect(failures.all.first?.action == .close)
        #expect(failures.all.first?.error == refused)
        #expect(!busy.isBusy)
        served.store.stop()
    }

    /// The link drops under an awaited action: the store fails it, and the section
    /// is not left busy.
    @Test func aDropEndsTheActionAndTheBusyState() async {
        let (served, busy, failures, actions) = await section()
        let activated = Task { try await actions.activate(row, workspace) }
        _ = await served.request(1)
        #expect(busy.isBusy)
        served.drop()
        await #expect(throws: ControlError.self) { _ = try await activated.value }
        #expect(failures.all.first?.action == .activate)
        #expect(failures.all.first?.error?.code == "connection-lost")
        #expect(failures.all.first?.error?.message.isEmpty == false)
        #expect(!busy.isBusy)
        served.store.stop()
    }

    /// Reconnect under an awaited action: the action fails with a lost connection,
    /// its section's state says the user abandoned it, and that failure is not one
    /// to report.
    @Test func aReconnectUnderAnActionLeavesAFailureThatIsNotReported() async {
        let (served, busy, failures, actions) = await section()
        let activated = Task { try await actions.activate(row, workspace) }
        _ = await served.request(1)
        // What the header's Reconnect does.
        busy.abandon()
        served.store.stop()
        served.store.start()
        await #expect(throws: ControlError.self) { _ = try await activated.value }
        let error = failures.all.first?.error
        #expect(error?.code == "connection-lost")
        #expect(busy.abandoned)
        #expect(!busy.isBusy)
        #expect(error.map { !ActionAlert.reports($0, storeIsCurrent: true, abandoned: busy.abandoned) } == true)
        served.store.stop()
    }

    /// An action on a store with no connection fails at once, and says so.
    @Test func anActionWithNoConnectionFailsAtOnce() async {
        let (served, busy, failures, actions) = await section()
        served.store.stop()
        await #expect(throws: ControlError.self) { try await actions.stop(row, workspace) }
        #expect(failures.all.first?.action == .stop)
        #expect(failures.all.first?.error?.code == "connection-lost")
        #expect(!busy.isBusy)
    }

    /// An answer that names no session has nothing for the pane to show. It is a
    /// failure, said like any other, and no empty session is handed on.
    @Test(arguments: [SectionAction.activate, .restart])
    func anAnswerThatNamesNoSessionIsAFailure(_ action: SectionAction) async {
        let (served, busy, failures, actions) = await section()
        let answered = Task {
            try await action == .activate
                ? actions.activate(row, workspace) : actions.restart(row, workspace)
        }
        served.answer(await served.request(1), #"{"session":""}"#)
        await #expect(throws: SectionActions.noSession) { _ = try await answered.value }
        #expect(failures.all.first?.action == action)
        #expect(failures.all.first?.error == SectionActions.noSession)
        #expect(!busy.isBusy)
        served.store.stop()
    }
}

/// What a section does with its processes, tests and checks: requests on its store
/// through its `SectionRequests`, over the package's real `WorkspaceStore`.
@MainActor
@Suite struct JobActionsTests {
    private let workspace = UUID()

    private func ref(_ kind: JobKind, _ name: String) -> JobRef {
        JobRef(workspace: workspace, kind: kind, name: name)
    }

    /// A section of a Mac that carries jobs, with its requests and what it put in the pane.
    private final class Shown {
        var refs: [ProcessLogRef] = []
    }

    private func section(_ source: SectionSource = .local)
        async -> (ServedStore, SectionRequests, Shown, JobActions) {
        let served = ServedStore()
        await served.connect()
        await served.send(jobs: [JobWorkspace(workspace: workspace)])
        let requests = SectionRequests()
        let shown = Shown()
        let actions = JobActions.make(store: served.store, requests: requests, section: source,
                                      show: { shown.refs.append($0) })
        return (served, requests, shown, actions)
    }

    private func job(of request: SentRequest?) -> JobRef? {
        guard let request else { return nil }
        return try? ControlJSON.decode(JobRef.self, from: Data(request.params.utf8))
    }

    /// Each action is one request on the section's store, naming its job by `JobRef`.
    @Test func eachActionSendsItsMethodWithItsJob() async {
        let (served, requests, _, actions) = await section()
        let cases: [(String, (JobRef) -> Void, JobRef)] = [
            (ControlMethod.jobStart, actions.start, ref(.process, "npm")),
            (ControlMethod.jobStop, actions.stop, ref(.process, "npm")),
            (ControlMethod.jobRestart, actions.restart, ref(.process, "queue")),
            (ControlMethod.jobKill, actions.kill, ref(.test, "unit")),
            (ControlMethod.jobClearLog, actions.clearLog, ref(.check, "lock")),
            // A check's Run now and a test's Run are a start of their kind.
            (ControlMethod.jobStart, actions.start, ref(.check, "lock")),
            (ControlMethod.jobStart, actions.start, ref(.test, "unit")),
        ]
        for (index, (method, act, job)) in cases.enumerated() {
            act(job)
            let request = await served.request(index + 1)
            #expect(request?.method == method)
            #expect(self.job(of: request) == job)
            served.answer(request)
        }
        actions.runAllTests(workspace)
        let request = await served.request(cases.count + 1)
        #expect(request?.method == ControlMethod.jobRunAllTests)
        #expect(request?.params == #"{"workspace":"\#(workspace.uuidString)"}"#)
        served.answer(request, #"{"started":2}"#)
        #expect(requests.message == nil)
        served.store.stop()
    }

    /// A refusal is said in the section, in the server's words.
    @Test func aRefusalIsSaidInTheSection() async {
        let (served, requests, _, actions) = await section()
        actions.restart(ref(.process, "old"))
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.invalid, message: "It is no longer in wietty.json."))
        await controlUntil("the message") { requests.message != nil }
        #expect(requests.message == "It is no longer in wietty.json.")
        served.store.stop()
    }

    /// A request on a store that is no longer the section's (an edited connection)
    /// says nothing when it fails: `reports` is asked first.
    @Test func aFailureThatIsNoLongerTheSectionsIsNotSaid() async {
        let served = ServedStore()
        await served.connect()
        await served.send(jobs: [JobWorkspace(workspace: workspace)])
        let requests = SectionRequests()
        final class Current { var value = false; var asked = 0 }
        let current = Current()
        let actions = JobActions.make(store: served.store, requests: requests, section: .connection(UUID()),
                                      reports: { current.asked += 1; return current.value }, show: { _ in })
        actions.start(ref(.process, "npm"))
        served.fail(await served.request(1), ControlError(code: ControlErrorCode.invalid, message: "first"))
        await controlUntil("the first failure asked about") { current.asked == 1 }
        #expect(requests.message == nil)
        // The control: the same store while it is current, through the same requests.
        current.value = true
        actions.start(ref(.process, "npm"))
        served.fail(await served.request(2), ControlError(code: ControlErrorCode.invalid, message: "second"))
        await controlUntil("the second message") { requests.message != nil }
        #expect(requests.message == "second")
        served.store.stop()
    }

    /// A `not-found` is dropped: the state already shows the job is gone.
    @Test func aNotFoundShowsNothing() async {
        let (served, requests, _, actions) = await section()
        actions.stop(ref(.process, "gone"))
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.notFound, message: "No such process."))
        // A request of the test's own after it, through the same requests: once its
        // failure is said, the first one's answer has been read.
        actions.kill(ref(.process, "other"))
        served.fail(await served.request(2), ControlError(code: ControlErrorCode.invalid, message: "second"))
        await controlUntil("the second message") { requests.message != nil }
        #expect(requests.message == "second")
        served.store.stop()
    }

    /// Open log sends nothing: it puts the log of its own section in the pane.
    @Test(arguments: [SectionSource.local, .connection(UUID())])
    func openLogShowsTheLogOfItsSection(_ source: SectionSource) async {
        let (served, _, shown, actions) = await section(source)
        actions.openLog(ref(.test, "unit"))
        #expect(shown.refs == [ProcessLogRef(section: source, job: ref(.test, "unit"))])
        #expect(served.requests.isEmpty)
        served.store.stop()
    }

    /// A section offers jobs only once its store has a `jobs` part.
    @Test func aSectionWithoutAJobsPartHasNoJobs() async {
        let served = ServedStore()
        await served.connect()
        var actions = SectionActions.requestsOnly()
        actions.jobs = JobActions.noop
        #expect(actions.withJobs(of: served.store).jobs == nil)
        #expect(SectionActions.requestsOnly().withJobs(of: served.store).jobs == nil)
        await served.send(jobs: [])
        #expect(actions.withJobs(of: served.store).jobs != nil)
        #expect(actions.withJobs(of: served.store).offered != SectionActions.requestsOnly().offered)
        served.store.stop()
    }
}

/// What a section does with a workspace's config: requests on its store, reported
/// through its `SectionRequests`.
@MainActor
@Suite struct ConfigActionsTests {
    private let workspace = UUID()

    private func section(edit: ((UUID) -> Void)? = nil, approval: @escaping (UUID) -> Void = { _ in })
        async -> (ServedStore, SectionRequests, ConfigActions) {
        let served = ServedStore()
        await served.connect()
        await served.send(config: [WorkspaceConfigState(workspace: workspace)])
        let requests = SectionRequests()
        let actions = ConfigActions.make(store: served.store, requests: requests,
                                         edit: edit, askApproval: approval)
        return (served, requests, actions)
    }

    private func workspace(of request: SentRequest?) -> UUID? {
        guard let request else { return nil }
        return (try? ControlJSON.decode(WorkspaceParams.self, from: Data(request.params.utf8)))?.workspace
    }

    @Test func enableSyncSendsItsMethodWithTheWorkspace() async {
        let (served, _, actions) = await section()
        actions.enableSync(workspace)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.configEnableSync)
        #expect(self.workspace(of: request) == workspace)
        served.store.stop()
    }

    @Test func applySendsItsMethodWithTheWorkspace() async {
        let (served, _, actions) = await section()
        actions.apply(workspace)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.configApply)
        #expect(self.workspace(of: request) == workspace)
        served.store.stop()
    }

    /// The window's two dialogs are handed in and called as they are, with no request.
    @Test func editAndAskApprovalAreTheClosuresHandedIn() async {
        var edited: [UUID] = []
        var asked: [UUID] = []
        let (served, _, actions) = await section(edit: { edited.append($0) }, approval: { asked.append($0) })
        actions.edit?(workspace)
        actions.askApproval(workspace)
        #expect(edited == [workspace])
        #expect(asked == [workspace])
        #expect(served.requests.isEmpty)
        served.store.stop()
    }

    @Test func noEditIsKept() async {
        let (served, _, actions) = await section()
        #expect(actions.edit == nil)
        served.store.stop()
    }

    @Test func anInvalidRequestShowsTheServersMessage() async {
        let (served, requests, actions) = await section()
        actions.enableSync(workspace)
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.invalid, message: "Config sync is already on."))
        await controlUntil("the message") { requests.message != nil }
        #expect(requests.message == "Config sync is already on.")
        served.store.stop()
    }

    @Test func aNotFoundShowsNothing() async {
        let (served, requests, actions) = await section()
        actions.apply(workspace)
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.notFound, message: "No such workspace."))
        // A request of the test's own after it, through the same requests: once its
        // failure is said, the first one's answer has been read.
        actions.enableSync(workspace)
        served.fail(await served.request(2), ControlError(code: ControlErrorCode.invalid, message: "second"))
        await controlUntil("the second message") { requests.message != nil }
        #expect(requests.message == "second")
        served.store.stop()
    }

    // MARK: the question after ⟳ and Enable config sync

    /// What the window does with `askApproval`: asks only when lines wait at that moment
    /// (`ContentView.askApproval`, through `ConfigApproval.asking`). Each call is kept,
    /// with what it asked.
    @MainActor private final class Asks {
        var calls: [(workspace: UUID, asked: WorkspaceAddress?)] = []
    }

    private let other = UUID()

    private func asking(on served: ServedStore, into asks: Asks) -> (UUID) -> Void {
        { [served] workspace in
            asks.calls.append((workspace, ConfigApproval.asking(
                WorkspaceAddress(section: .local, workspace: workspace),
                workspaces: served.store.workspaces, config: served.store.config)))
        }
    }

    private func askingSection() async -> (ServedStore, SectionRequests, ConfigActions, Asks) {
        let served = ServedStore()
        await served.connect([Workspace(id: workspace, name: "demo", terminals: []),
                              Workspace(id: other, name: "other", terminals: [])])
        await served.send(config: [WorkspaceConfigState(workspace: workspace, sync: true, changed: true),
                                   WorkspaceConfigState(workspace: other, sync: false)])
        let requests = SectionRequests()
        let asks = Asks()
        let actions = ConfigActions.make(store: served.store, requests: requests, edit: nil,
                                         askApproval: asking(on: served, into: asks))
        return (served, requests, actions, asks)
    }

    /// The server writes the state its action produced before the response, so the
    /// pending lines are in the store when the answer is read.
    @Test(arguments: [ControlMethod.configApply, ControlMethod.configEnableSync])
    func aRequestThatBringsPendingLinesAsks(_ method: String) async {
        let (served, _, actions, asks) = await askingSection()
        if method == ControlMethod.configApply { actions.apply(workspace) } else { actions.enableSync(workspace) }
        let request = await served.request(1)
        #expect(request?.method == method)
        await served.send(config: [WorkspaceConfigState(workspace: workspace, sync: true, changed: true,
                                                        pending: ["npm run dev"]),
                                   WorkspaceConfigState(workspace: other, sync: false)])
        served.answer(request)
        await controlUntil("the ask") { !asks.calls.isEmpty }
        #expect(asks.calls.count == 1)
        #expect(asks.calls.first?.asked == WorkspaceAddress(section: .local, workspace: workspace))
        served.store.stop()
    }

    @Test(arguments: [ControlMethod.configApply, ControlMethod.configEnableSync])
    func aRequestThatBringsNoPendingLinesAsksNothing(_ method: String) async {
        let (served, _, actions, asks) = await askingSection()
        if method == ControlMethod.configApply { actions.apply(workspace) } else { actions.enableSync(workspace) }
        let request = await served.request(1)
        await served.send(config: [WorkspaceConfigState(workspace: workspace, sync: true),
                                   WorkspaceConfigState(workspace: other, sync: false)])
        served.answer(request)
        await controlUntil("the answer read") { !asks.calls.isEmpty }
        #expect(asks.calls.count == 1)
        #expect(asks.calls.first?.asked == nil)
        served.store.stop()
    }

    /// A refused request asks nothing. A second request, for another workspace, that
    /// succeeds is asked about after it: had the first asked, its call would be first.
    @Test(arguments: [ControlMethod.configApply, ControlMethod.configEnableSync])
    func aRefusedRequestAsksNothing(_ method: String) async {
        let (served, requests, actions, asks) = await askingSection()
        if method == ControlMethod.configApply { actions.apply(workspace) } else { actions.enableSync(workspace) }
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.invalid, message: "Config sync is already on."))
        await controlUntil("the refusal") { requests.message != nil }
        actions.enableSync(other)
        served.answer(await served.request(2))
        await controlUntil("the second ask") { asks.calls.contains { $0.workspace == other } }
        #expect(asks.calls.map(\.workspace) == [other])
        served.store.stop()
    }

    /// A failure that is no longer the section's (an edited connection) says nothing:
    /// `reports` is asked first.
    @Test func aFailureOfAReplacedStoreIsNotSaid() async {
        let served = ServedStore()
        await served.connect()
        await served.send(config: [])
        let requests = SectionRequests()
        final class Asked { var count = 0 }
        let asked = Asked()
        let actions = ConfigActions.make(store: served.store, requests: requests,
                                         reports: { asked.count += 1; return false },
                                         edit: nil, askApproval: { _ in })
        actions.enableSync(workspace)
        served.fail(await served.request(1), ControlError(code: ControlErrorCode.invalid, message: "first"))
        await controlUntil("the failure asked about") { asked.count == 1 }
        #expect(requests.message == nil)
        served.store.stop()
    }

    /// A section keeps its config actions only once its store has a `config` part.
    @Test func aSectionWithoutAConfigPartHasNoConfig() async {
        let served = ServedStore()
        await served.connect()
        var actions = SectionActions.requestsOnly()
        actions.config = ConfigActions.noop
        #expect(actions.withConfig(of: served.store).config == nil)
        #expect(SectionActions.requestsOnly().withConfig(of: served.store).config == nil)
        await served.send(config: [])
        #expect(actions.withConfig(of: served.store).config != nil)
        #expect(actions.withConfig(of: served.store).offered != SectionActions.requestsOnly().offered)
        served.store.stop()
    }

    // MARK: perform

    @Test func performAnswersTrueForARequestThatSucceeds() async {
        let requests = SectionRequests()
        let done = await requests.perform { }
        #expect(done)
        #expect(requests.message == nil)
    }

    @Test func performAnswersFalseWithTheMessageForAFailure() async {
        let requests = SectionRequests()
        let done = await requests.perform {
            throw ControlError(code: ControlErrorCode.invalid, message: "That name is already in use.")
        }
        #expect(!done)
        #expect(requests.message == "That name is already in use.")
    }

    @Test func performAnswersFalseWithNoMessageForANotFound() async {
        let requests = SectionRequests()
        let done = await requests.perform {
            throw ControlError(code: ControlErrorCode.notFound, message: "No such row.")
        }
        #expect(!done)
        #expect(requests.message == nil)
    }

    @Test func performKeepsAnotherErrorsDescription() async {
        struct Broken: LocalizedError { var errorDescription: String? { "broken" } }
        let requests = SectionRequests()
        #expect(await requests.perform { throw Broken() } == false)
        #expect(requests.message == "broken")
        // `reports` is asked, and a failure that is no longer the section's says nothing.
        let other = SectionRequests()
        #expect(await other.perform(reports: { false }) { throw Broken() } == false)
        #expect(other.message == nil)
    }
}

/// The row a prompt template is typed into: the row the pane shows, of any section.
@Suite struct TemplateTargetTests {
    private let terminal = UUID()

    @Test func aRowOfThisMacIsTheTarget() {
        #expect(TemplateTarget.row(in: .local(terminal)) == .local(terminal))
    }

    @Test func aRowOfAnotherMacIsTheTarget() {
        let address = RowAddress(source: .connection(UUID()), terminal: terminal)
        #expect(TemplateTarget.row(in: .row(address)) == address)
    }

    @Test func nothingElseIsATarget() {
        #expect(TemplateTarget.row(in: .processLog(ProcessLogRef(section: .local, job: JobRef(workspace: UUID(), kind: .process, name: "dev")))) == nil)
        #expect(TemplateTarget.row(in: .settings) == nil)
        #expect(TemplateTarget.row(in: .workspaceSettings(WorkspaceAddress(section: .local, workspace: UUID()))) == nil)
        #expect(TemplateTarget.row(in: .none) == nil)
    }
}
