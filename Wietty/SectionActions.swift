import Foundation
import Observation
import WiettyCore
import WiettyShared

/// What a section can do for its workspaces and rows.
///
/// The nine requests at the top are the ones the control channel has a method for,
/// so every section has them, this Mac's own and another's. The two dialogs after
/// them are the window's, set for every section. Every other member is optional: nil
/// means the section cannot, and the card then offers no item for it. That is what
/// `WorkspaceMenu` and `TerminalRowMenu` build their lists from, in place of a flag
/// saying whether the card is local.
///
/// The row an action receives is the row as it is when the user acts, with its live
/// title and run state. The workspace it receives is the one the card was drawn
/// with: it names the workspace and its rows, and its rows may lack what ticks.
///
/// What a card draws of processes, tests and checks comes from its store's `jobs`
/// part, and what it does with them is `jobs`, for this Mac's section and another's
/// alike.
@MainActor
struct SectionActions {
    // MARK: The nine requests of the control channel

    /// The "Claude" item of an empty agent list: a row of kind `claude` with no agent.
    var openClaude: (Workspace) async throws -> TerminalOpenResult
    var openTerminal: (Workspace) async throws -> TerminalOpenResult
    /// Starts one of the section's agents, with the arguments typed for it, or with
    /// its defaults for nil (an empty string runs it bare).
    var openAgent: (Agent, String?, Workspace) async throws -> TerminalOpenResult
    /// Answers the session the row has once it is started.
    var activate: (TerminalRow, Workspace) async throws -> String
    /// Answers the row's new session.
    var restart: (TerminalRow, Workspace) async throws -> String
    /// Ends the row's session and keeps the row.
    var stop: (TerminalRow, Workspace) async throws -> Void
    /// Ends the row's session and removes the row.
    var close: (TerminalRow, Workspace) async throws -> Void
    /// Gives the row a name of its own.
    var rename: (TerminalRow, Workspace, String) async throws -> Void
    /// Types text into the row's terminal, with no newline of its own.
    var sendText: (TerminalRow, Workspace, String) async throws -> Void

    // MARK: The window's dialogs, set for every section

    /// Opens the window's rename dialog for a terminal row. Nil offers no item.
    var askRename: ((TerminalRow, Workspace) -> Void)?
    /// Opens the window's dialog for what to run an agent with. Nil offers no item.
    var askAgentArguments: ((Agent, Workspace) -> Void)?

    // MARK: The workspace's menu

    /// Opens the directory browser, whose Add sends `workspace.create`.
    var addWorkspace: (() -> Void)?

    // MARK: Managing the workspaces, on the section's store

    // Set for every section (`managing`), and offered by a card only where its store
    // manages (`WorkspaceCardActions.canManage`). Each acts on its store through the
    // section's `SectionRequests`, never through `ProjectStore`.

    /// Opens the window's dialog that renames the workspace.
    var renameWorkspace: ((Workspace) -> Void)?
    /// Gives the workspace back the name it has of its own.
    var resetWorkspaceName: ((Workspace) -> Void)?
    /// Puts the workspace in a group, or in none for nil.
    var setWorkspaceGroup: ((Workspace, UUID?) -> Void)?
    /// Opens the window's dialog that names a new group for the workspace.
    var askNewGroup: ((Workspace) -> Void)?
    /// Opens the window's confirmation of the workspace's removal.
    var removeWorkspace: ((Workspace) -> Void)?
    /// A card was dropped: the dragged workspace, and the one it lands before, or
    /// nil for the end of the list. Drawn by the section, not by a card.
    var moveWorkspace: ((_ dragged: UUID, _ before: UUID?) -> Void)?
    /// A tap on a card's header, by workspace id: asks for the opposite of the
    /// collapse the state carries.
    var toggleWorkspaceCollapsed: ((UUID) -> Void)?

    // MARK: A workspace's config, on the section's store

    /// What the card's config markers and its Edit workspace… and Enable config sync
    /// do: requests on the section's store (`ConfigActions.make`). Set by the window
    /// for every section, and kept by a section only where its store has a `config`
    /// part (`withConfig(of:)`), so nil means the section offers none of it: a Mac of
    /// 2.3.0 sends no `config` part.
    var config: ConfigActions?

    // MARK: Processes, tests and checks, on the section's store

    /// What the card's process rows, test buttons, Checks submenu and `!` marker do:
    /// requests on the section's store (`JobActions.make`). Set by the window for
    /// every section, and kept by a section only where its store has a `jobs` part
    /// (`withJobs(of:)`), so nil means the section offers none of it: a Mac of 2.2.0
    /// sends no `jobs` part.
    var jobs: JobActions?

    /// Which of the optional actions exist, in the order they are declared. This is
    /// the one thing about a section's actions that a card draws (its menus are built
    /// from it), so it is what a card compares to know whether to draw again.
    var offered: [Bool] {
        [askRename != nil, askAgentArguments != nil, addWorkspace != nil,
         config != nil, config?.edit != nil,
         renameWorkspace != nil, resetWorkspaceName != nil, setWorkspaceGroup != nil,
         askNewGroup != nil, removeWorkspace != nil, moveWorkspace != nil,
         toggleWorkspaceCollapsed != nil,
         jobs != nil]
    }
}

/// What a section does with its processes, tests and checks: each a request on its
/// store, by the job's `JobRef`, never a call on a `ManagedProcess`.
///
/// Not awaited through `SectionBusy`, as the requests that manage workspaces are not
/// (`SectionRequests`): a failure is said in the section, with the server's words, and
/// a `not-found` is dropped, since the state already shows the change.
@MainActor
struct JobActions {
    var start: (JobRef) -> Void
    var stop: (JobRef) -> Void
    var restart: (JobRef) -> Void
    var kill: (JobRef) -> Void
    var clearLog: (JobRef) -> Void
    /// Starts every test of the workspace that is not running.
    var runAllTests: (UUID) -> Void
    /// Puts the job's log in the pane: no request, the pane's feed subscribes.
    var openLog: (JobRef) -> Void

    /// The actions of a section, on its store, reporting through its requests.
    ///
    /// - Parameter section: the section the store serves, which the log's ref names.
    /// - Parameter reports: whether a failure is still this section's to show: false
    ///   for a store that an edited connection has replaced since (`SectionRequests.run`).
    /// - Parameter show: puts a log in the pane.
    static func make(store: WorkspaceStore, requests: SectionRequests, section: SectionSource,
                     reports: @escaping @MainActor () -> Bool = { true },
                     show: @escaping (ProcessLogRef) -> Void) -> JobActions {
        @MainActor func request(_ work: @escaping @MainActor () async throws -> Void) {
            requests.run(reports: reports, work)
        }
        return JobActions(
            start: { job in request { try await store.startJob(job) } },
            stop: { job in request { try await store.stopJob(job) } },
            restart: { job in request { try await store.restartJob(job) } },
            kill: { job in request { try await store.killJob(job) } },
            clearLog: { job in request { try await store.clearLog(of: job) } },
            runAllTests: { workspace in request { _ = try await store.runAllTests(in: workspace) } },
            openLog: { job in show(ProcessLogRef(section: section, job: job)) })
    }
}

extension SectionActions {
    /// These actions as a section of `store` offers them: `jobs` only where the store
    /// has a `jobs` part. Asked by the section each time it is drawn, so a store that
    /// gains its part offers the jobs from then on (`offered` changes, and its cards
    /// are drawn again).
    func withJobs(of store: WorkspaceStore) -> SectionActions {
        guard !store.supportsJobs, jobs != nil else { return self }
        var actions = self
        actions.jobs = nil
        return actions
    }
}

/// What a section does with a workspace's config: each a request on its store, by
/// workspace id, reporting through the section's requests.
///
/// Like `JobActions`, not awaited through `SectionBusy`: a failure is said in the
/// section with the server's words, and a `not-found` is dropped.
@MainActor
struct ConfigActions {
    /// Opens the workspace's Edit page. Nil offers no Edit workspace….
    var edit: ((UUID) -> Void)?
    /// `config.enable_sync`: writes the workspace's `wietty.json`, or adopts the one that
    /// is there. When it succeeded, asks (`askApproval`) about lines the file brought.
    var enableSync: (UUID) -> Void
    /// `config.apply`: reads a `wietty.json` that changed on disk. When it succeeded, asks
    /// (`askApproval`) about lines the file brought.
    var apply: (UUID) -> Void
    /// Opens the window's approval sheet for the workspace's pending lines.
    var askApproval: (UUID) -> Void

    /// The actions of a section, on its store, reporting through its requests.
    ///
    /// Apply and Enable config sync are this client's own asks for the file, so when one
    /// succeeded this client asks about the lines it brought: `askApproval`, which opens
    /// the sheet only when lines wait at that moment (`ConfigApproval.asking`). The server
    /// writes the state an action produced before its response, and the store reads them
    /// in that order, so the entry's `pending` is there when the answer is. A refusal asks
    /// nothing. Every other client keeps the marker only.
    ///
    /// - Parameter reports: whether a failure is still this section's to show: false
    ///   for a store that an edited connection has replaced since (`SectionRequests.run`).
    static func make(store: WorkspaceStore, requests: SectionRequests,
                     reports: @escaping @MainActor () -> Bool = { true },
                     edit: ((UUID) -> Void)?, askApproval: @escaping (UUID) -> Void) -> ConfigActions {
        ConfigActions(
            edit: edit,
            enableSync: { workspace in
                Task { @MainActor in
                    if await enableSync(workspace, on: store, requests: requests, reports: reports) {
                        askApproval(workspace)
                    }
                }
            },
            apply: { workspace in
                Task { @MainActor in
                    if await requests.perform(reports: reports, { try await store.applyConfig(of: workspace) }) {
                        askApproval(workspace)
                    }
                }
            },
            askApproval: askApproval)
    }

    /// `config.enable_sync` through the section's requests, awaited: what the card's
    /// menu and the Edit workspace page send. True when the server agreed.
    @discardableResult
    static func enableSync(_ workspace: UUID, on store: WorkspaceStore, requests: SectionRequests,
                           reports: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        await requests.perform(reports: reports) { try await store.enableConfigSync(for: workspace) }
    }
}

extension SectionActions {
    /// These actions as a section of `store` offers them: `config` only where the
    /// store has a `config` part, as `withJobs(of:)` does for `jobs`.
    func withConfig(of store: WorkspaceStore) -> SectionActions {
        guard !store.supportsConfig, config != nil else { return self }
        var actions = self
        actions.config = nil
        return actions
    }
}

/// One of the actions the control channel has a method for, as far as a failure has
/// to name it: the nine requests of a `SectionActions`, and the refresh of git state,
/// which is the sidebar's own button and no card's.
enum SectionAction: Equatable, CaseIterable, Sendable {
    case openTerminal, openClaude, openAgent, activate, restart, stop, close, rename, sendText, refreshGit
}

/// Runs one request of a section and keeps the message of the last failure for the
/// section to show. A `not-found` is dropped: the state already shows the change.
///
/// For the requests that manage a section's workspaces (`WorkspaceManagement`). They
/// are not awaited through `SectionBusy` and raise no alert: a failure is said in
/// the section it belongs to, under its header, with the server's words, and stays
/// until it is dismissed or another failure replaces it. A request that succeeds
/// leaves an earlier message as it is.
///
/// An object, as `SectionBusy` is, because a request outlives the view that made it.
@MainActor
@Observable
final class SectionRequests {
    private(set) var message: String?

    /// Starts `request`. Answers the task it runs in, which only a test awaits: the
    /// sidebar has nothing to wait for, since a change comes back in the state.
    ///
    /// - Parameter reports: asked when the request fails, whether the failure is
    ///   still this section's to show. False for a request made on a store that has
    ///   since been replaced (an edited connection): its failure is the old store's,
    ///   as `ActionAlert.reports` holds for the section's other actions.
    @discardableResult
    func run(reports: @escaping @MainActor () -> Bool = { true },
             _ request: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            _ = await perform(reports: reports, request)
        }
    }

    /// Awaits `request`. True when it succeeded. On a failure it keeps the message by
    /// the rules of `run`: a `not-found` is dropped, and `reports` is asked. False
    /// then, whether the message was kept or not.
    @discardableResult
    func perform(reports: @escaping @MainActor () -> Bool = { true },
                 _ request: @escaping @MainActor () async throws -> Void) async -> Bool {
        do {
            try await request()
            return true
        } catch let error as ControlError {
            // Another client removed what this request named, and the state
            // already shows it.
            guard error.code != ControlErrorCode.notFound, reports() else { return false }
            message = error.message
        } catch {
            guard reports() else { return false }
            message = error.localizedDescription
        }
        return false
    }

    func dismiss() {
        message = nil
    }
}

/// The `SectionRequests` of every connection's section, by connection, kept the way
/// `SectionBusyStates` keeps their busy states: one object per connection for as long
/// as it is there, so a message survives the section being drawn again.
@MainActor
@Observable
final class SectionRequestsStates {
    private var states: [UUID: SectionRequests] = [:]

    /// The requests of a connection, or nil for one `keep` has not been told of.
    func state(for connection: UUID) -> SectionRequests? {
        states[connection]
    }

    /// Makes the set of states that of `connections`, as `SectionBusyStates.keep`.
    func keep(_ connections: [UUID]) {
        var next: [UUID: SectionRequests] = [:]
        for id in connections {
            next[id] = states[id] ?? SectionRequests()
        }
        guard Set(next.keys) != Set(states.keys) else { return }
        states = next
    }
}

/// Whether one of a section's awaited actions is under way.
///
/// One per section, so a Mac that is slow to answer holds its own section and no
/// other. While `isBusy` the section's cards are disabled and its header shows a
/// spinner, and a second action is not started: `run` throws
/// `SectionActionFailure.busy` for it, which nothing shows.
///
/// An object and not a view's state, because an action outlives the view that
/// started it: the sidebar is lazy, and a section scrolled away is not there to be
/// told its action ended.
@MainActor
@Observable
final class SectionBusy {
    private(set) var isBusy = false
    /// The row the action under way is for, or nil: no action runs, or the one that
    /// does is for no row (an open). What the pane reads to know that the row it
    /// shows is being restarted, closed or started by this window
    /// (`TerminalPaneContent.transit`).
    private(set) var actingOn: UUID?
    /// The user ended the connection under the last action that ran, or the one
    /// that runs, by pressing Reconnect. That action then fails with
    /// `connection-lost`, which is what they asked for and no news. Read by whoever
    /// reports the failure (`ActionAlert.reports`); false again when the next
    /// action starts.
    @ObservationIgnored private(set) var abandoned = false
    /// Who waits for the action under way to end (`whenIdle`).
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Runs `work` unless an action of this section is under way, and is busy until
    /// it returns or throws.
    ///
    /// - Parameter row: the row the action is for, or nil for one that is for none.
    func run<T>(on row: UUID? = nil, _ work: @MainActor () async throws -> T) async throws -> T {
        guard !isBusy else { throw SectionActionFailure.busy }
        isBusy = true
        actingOn = row
        abandoned = false
        defer {
            isBusy = false
            actingOn = nil
            let waiters = idleWaiters
            idleWaiters = []
            waiters.forEach { $0.resume() }
        }
        return try await work()
    }

    /// Returns when no action of the section is under way: at once when none is,
    /// and otherwise when the one that is has ended, and any that got in before the
    /// caller did. For an action that must not be dropped for a press that came at a
    /// bad moment (a tapped notification). An action ends at the latest when its
    /// request times out, so this does too.
    func whenIdle() async {
        while isBusy {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    /// The user is about to end the connection themselves. Marks the action under
    /// way, if there is one, as abandoned.
    func abandon() {
        if isBusy { abandoned = true }
    }
}

/// The `SectionBusy` of every connection's section, by connection.
///
/// Held by the window, so a section's state is the same object each time the section
/// is drawn, and the pane's stopped screen finds the one its connection's section uses.
///
/// Nothing is made while a view is drawn: `keep` makes a state for each connection
/// there is and forgets the ones that went, and is called when the list of
/// connections changes. `@Observable`, so a section that was drawn before its state
/// existed is drawn again when it does. An action under way holds its own state, so
/// forgetting one does not leave that action without it.
@MainActor
@Observable
final class SectionBusyStates {
    private var states: [UUID: SectionBusy] = [:]

    /// The state of a connection, or nil for one `keep` has not been told of.
    func state(for connection: UUID) -> SectionBusy? {
        states[connection]
    }

    /// Makes the set of states that of `connections`: a new state for each one that
    /// has none, the same state for each that has one, and none for any other.
    func keep(_ connections: [UUID]) {
        var next: [UUID: SectionBusy] = [:]
        for id in connections {
            next[id] = states[id] ?? SectionBusy()
        }
        guard Set(next.keys) != Set(states.keys) else { return }
        states = next
    }
}

extension SectionActions {
    /// What the server answers when it names no session, which it should not: an
    /// activation or a restart that left the row without one is a `failed` there.
    static let noSession = ControlError(code: "failed", message: "The answer named no session to show.")

    /// The nine requests on a `WorkspaceStore`, and no other action: what every
    /// section can do, this Mac's own and another's.
    ///
    /// Each is awaited through `busy`, so one at a time per section. Each names its
    /// row or its workspace by id and reads nothing else from what it is handed, so a
    /// card that was not drawn again acts on the right row all the same.
    ///
    /// - Parameter failed: called once for an action that threw, before the error is
    ///   thrown on, with what the store threw: a `ControlError`. Not called for an
    ///   action that was not started because the section was busy.
    static func requests(on store: WorkspaceStore, busy: SectionBusy,
                    failed: @escaping @MainActor (SectionAction, any Error) -> Void) -> SectionActions {
        @MainActor func run<T>(_ action: SectionAction, on row: UUID? = nil,
                               _ work: @MainActor () async throws -> T) async throws -> T {
            do {
                return try await busy.run(on: row, work)
            } catch SectionActionFailure.busy {
                throw SectionActionFailure.busy
            } catch {
                failed(action, error)
                throw error
            }
        }
        @MainActor func named(_ session: String) throws -> String {
            guard !session.isEmpty else { throw noSession }
            return session
        }
        return SectionActions(
            openClaude: { workspace in
                try await run(.openClaude) {
                    try await store.openTerminal(in: workspace.id, kind: RowKind.claude)
                }
            },
            openTerminal: { workspace in
                try await run(.openTerminal) {
                    try await store.openTerminal(in: workspace.id, kind: RowKind.terminal)
                }
            },
            openAgent: { agent, arguments, workspace in
                try await run(.openAgent) {
                    try await store.openTerminal(in: workspace.id, kind: RowKind.claude,
                                                 agent: agent.id, arguments: arguments)
                }
            },
            activate: { row, _ in
                try await run(.activate, on: row.id) { try named(await store.activate(terminal: row.id)) }
            },
            restart: { row, _ in
                try await run(.restart, on: row.id) { try named(await store.restart(terminal: row.id)) }
            },
            stop: { row, _ in try await run(.stop, on: row.id) { try await store.stop(terminal: row.id) } },
            close: { row, _ in
                try await run(.close, on: row.id) { try await store.close(terminal: row.id) }
            },
            rename: { row, _, name in
                try await run(.rename, on: row.id) { try await store.rename(terminal: row.id, to: name) }
            },
            sendText: { row, _, text in
                // Waits for the section instead of being refused: the text was picked
                // by the user, and a refusal nothing shows would lose it.
                while true {
                    await busy.whenIdle()
                    do {
                        return try await run(.sendText, on: row.id) {
                            try await store.send(terminal: row.id, text: text)
                        }
                    } catch SectionActionFailure.busy {
                        continue
                    }
                }
            })
    }
}

/// Why one of the requests was not made at all. Every other failure is a
/// `ControlError`, the server's or the store's.
enum SectionActionFailure: Error, Equatable {
    /// The section is busy with another action, and this one was not started.
    /// Nothing shows it.
    case busy
}

/// What an awaited action means for the pane once it answers, in every section:
/// this Mac's own and another Mac's.
enum RemoteActivation {
    /// Whether the row an awaited action answered for is put in the pane: the row
    /// that was activated, or the row an open made.
    ///
    /// An action can take seconds (a revival), and only its own section's cards are
    /// disabled meanwhile, so the user can have selected something else by the time
    /// it answers. The pane then stays where they put it. Nor is a row shown of a
    /// connection that was removed or edited while the answer was awaited.
    ///
    /// - Parameter before: what the pane showed when the action was started.
    /// - Parameter now: what it shows when the answer arrives.
    /// - Parameter storeIsCurrent: the store that answered is still the one the
    ///   controller holds for its connection.
    static func shows(before: PaneSelection, now: PaneSelection, storeIsCurrent: Bool) -> Bool {
        storeIsCurrent && before == now
    }
}

extension SectionActions {
    /// These actions, with what three of them mean for the pane of the window they
    /// are used in. The others mean nothing for it: a restart keeps the row, a row
    /// that was stopped or closed is seen in the section's state, and a rename or a
    /// typed text changes nothing about what the pane shows.
    ///
    /// **Activate.** A row with a running session is selected at once, and the action
    /// is made after it: its answer is not needed to show the row. Any other row has
    /// nothing to show yet, so the action is awaited and the row selected when it has
    /// answered (`RowTap.rule`). A failed activation throws as it did, and after the
    /// second kind selects nothing.
    ///
    /// **Open.** The row the answer names is selected, for a terminal, for Claude and
    /// for an agent.
    ///
    /// Whatever is selected after an answer is selected only when the pane still
    /// shows what it showed when the action was started (`RemoteActivation.shows`).
    ///
    /// **A tap while the section is busy touches nothing.** Its `activate` would not
    /// be sent, so the pane does not move for it either. It throws `busy`, which
    /// nothing shows.
    ///
    /// The same for every section. For this Mac's own, `show` makes the row the
    /// local selection, which also takes away what covers the terminal
    /// (`PaneRouter.show(_:local:)`): for a row with a running session at once,
    /// before anything is awaited, and so also for the row the pane had all along.
    ///
    /// - Parameter source: the section the rows belong to.
    /// - Parameter isBusy: whether an action of the section is under way
    ///   (`SectionBusy.isBusy`).
    /// - Parameter selection: what the pane shows, asked when it is needed.
    /// - Parameter storeIsCurrent: whether the section still acts on the store these
    ///   actions were made on.
    /// - Parameter show: puts a row in the pane.
    func selecting(in source: SectionSource,
                   isBusy: @escaping @MainActor () -> Bool,
                   selection: @escaping @MainActor () -> PaneSelection,
                   storeIsCurrent: @escaping @MainActor () -> Bool,
                   show: @escaping @MainActor (RowAddress) -> Void) -> SectionActions {
        @MainActor func showAfterAnswer(_ terminal: UUID, before: PaneSelection) {
            guard RemoteActivation.shows(before: before, now: selection(),
                                         storeIsCurrent: storeIsCurrent()) else { return }
            show(RowAddress(source: source, terminal: terminal))
        }
        @MainActor func opening(_ open: @escaping (Workspace) async throws -> TerminalOpenResult)
            -> (Workspace) async throws -> TerminalOpenResult {
            { workspace in
                let before = selection()
                let opened = try await open(workspace)
                showAfterAnswer(opened.terminal, before: before)
                return opened
            }
        }
        var actions = self
        let activate = self.activate
        actions.activate = { row, workspace in
            guard !isBusy() else { throw SectionActionFailure.busy }
            switch RowTap.rule(for: row) {
            case .showThenActivate:
                show(RowAddress(source: source, terminal: row.id))
                return try await activate(row, workspace)
            case .activateThenShow:
                let before = selection()
                let session = try await activate(row, workspace)
                showAfterAnswer(row.id, before: before)
                return session
            }
        }
        actions.openTerminal = opening(openTerminal)
        actions.openClaude = opening(openClaude)
        let openAgent = self.openAgent
        actions.openAgent = { agent, arguments, workspace in
            let before = selection()
            let opened = try await openAgent(agent, arguments, workspace)
            showAfterAnswer(opened.terminal, before: before)
            return opened
        }
        return actions
    }
}

extension SectionActions {
    /// The nine requests of this Mac's own section: requests on the local store
    /// (`requests`), with what they mean for this window's pane (`selecting`), by the
    /// rules a section of another Mac has. Nothing here knows `ProjectStore`: the
    /// core is asked over the channel, and answers there.
    ///
    /// The local store is never replaced, so it is always the current one.
    ///
    /// - Parameter selection: what the pane shows, asked when it is needed.
    /// - Parameter show: puts a row of this Mac in the pane
    ///   (`PaneRouter.show(_:local:)`).
    static func local(on store: WorkspaceStore, busy: SectionBusy,
                      failed: @escaping @MainActor (SectionAction, any Error) -> Void,
                      selection: @escaping @MainActor () -> PaneSelection,
                      show: @escaping @MainActor (RowAddress) -> Void) -> SectionActions {
        requests(on: store, busy: busy, failed: failed)
            .selecting(in: .local, isBusy: { busy.isBusy }, selection: selection,
                       storeIsCurrent: { true }, show: show)
    }
}

/// Rows of this Mac's own section, for what reaches a row from outside its card: a
/// request from the core to show a session (`TerminalSelection.show`), the pane's
/// stopped screen, and a tapped notification.
enum LocalRows {
    /// The row that has a session, and its workspace, or nil when no row of the
    /// state has it. Never for an empty session, which is every row that was not
    /// started.
    static func find(session: String, in workspaces: [Workspace]) -> (row: TerminalRow, workspace: Workspace)? {
        guard !session.isEmpty else { return nil }
        for workspace in workspaces {
            if let row = workspace.terminals.first(where: { $0.session == session }) {
                return (row, workspace)
            }
        }
        return nil
    }

    /// What the `close_surface` binding in a pane does (`TerminalPanes.onCloseRow`):
    /// the row of the local state with the pane's session is closed through `close`,
    /// the local section's, as the row's menu closes it. Nothing for a session no row
    /// has, nor for a pane of another Mac.
    static func closeHandler(workspaces: @escaping @MainActor () -> [Workspace],
                             close: @escaping @MainActor (TerminalRow, Workspace) async throws -> Void)
        -> @MainActor (PaneSessionRef) -> Void {
        { ref in
            guard case .local = ref.source,
                  let found = find(session: ref.session, in: workspaces()) else { return }
            Task { try? await close(found.row, found.workspace) }
        }
    }

    /// A row the core has and no state of the local store has carried yet, as far as
    /// an action needs it: its id. It has no session to show, so a tap on it is one
    /// that activates first (`RowTap.rule`).
    static func unseen(_ terminal: UUID, workspace: UUID,
                       name: String) -> (row: TerminalRow, workspace: Workspace) {
        (TerminalRow(id: terminal, session: "", label: "", kind: RowKind.terminal,
                     running: false, exited: false, needsAttention: false),
         Workspace(id: workspace, name: name, terminals: []))
    }

    /// What the stopped screen's Restart says when the row it is for is in no state
    /// of the local store.
    static let noRow = ControlError(code: ControlErrorCode.notFound,
                                    message: "The terminal is not in the sidebar's list. Try again in a moment.")
}

/// The row a prompt template is typed into.
enum TemplateTarget {
    /// The row the pane shows, of this Mac or of another, or nil when the pane shows
    /// no row (a log, a settings page, nothing). A template is typed into a row the
    /// user can see.
    static func row(in selection: PaneSelection) -> RowAddress? {
        if case let .row(address) = selection { return address }
        return nil
    }
}
