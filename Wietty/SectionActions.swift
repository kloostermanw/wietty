import Foundation
import Observation
import WiettyCore
import WiettyShared

/// What a section can do for its workspaces and rows.
///
/// The six at the top are the ones the control channel has a method for, so every
/// section has them. Every other member is optional: nil means the section cannot,
/// and the card then offers no item for it. That is what `WorkspaceMenu` and
/// `TerminalRowMenu` build their lists from, in place of a flag saying whether the
/// card is local.
///
/// The row an action receives is the row as it is when the user acts, with its live
/// title and run state. The workspace it receives is the one the card was drawn
/// with: it names the workspace and its rows, and its rows may lack what ticks.
///
/// A member that takes a `ManagedProcess` belongs to rows only a section with
/// `LocalWorkspaceExtras` draws (processes, tests, checks), so a section that has
/// the rows has the actions.
@MainActor
struct SectionActions {
    // MARK: The six with a method on the channel

    var openTerminal: (Workspace) async throws -> TerminalOpenResult
    var openClaude: (Workspace) async throws -> TerminalOpenResult
    /// Answers the session the row has once it is started.
    var activate: (TerminalRow, Workspace) async throws -> String
    /// Answers the row's new session.
    var restart: (TerminalRow, Workspace) async throws -> String
    /// Ends the row's session and keeps the row.
    var stop: (TerminalRow, Workspace) async throws -> Void
    /// Ends the row's session and removes the row.
    var close: (TerminalRow, Workspace) async throws -> Void

    // MARK: Rows, with no method yet

    var renameTerminal: ((TerminalRow, Workspace) -> Void)?
    var removeTerminal: ((TerminalRow, Workspace) -> Void)?

    // MARK: The workspace's menu, with no method yet

    /// Starts one of this Mac's agents with its default arguments.
    var addAgent: ((AgentDefinition, Workspace) -> Void)?
    /// The same, after asking what to run it with.
    var addAgentWithArgs: ((AgentDefinition, Workspace) -> Void)?
    var addWorkspace: (() -> Void)?
    var editWorkspace: ((Workspace) -> Void)?
    var renameWorkspace: ((Workspace) -> Void)?
    var enableConfigSync: ((Workspace) -> Void)?
    var removeWorkspace: ((Workspace) -> Void)?

    // MARK: The header's marker, with no method yet

    /// Applies a `wietty.json` that changed on disk.
    var applyConfig: ((Workspace) -> Void)?

    // MARK: Processes, tests and checks, with no method yet

    var startProcess: ((ManagedProcess, Workspace) -> Void)?
    var stopProcess: ((ManagedProcess, Workspace) -> Void)?
    var restartProcess: ((ManagedProcess, Workspace) -> Void)?
    var killProcess: ((ManagedProcess, Workspace) -> Void)?
    var openProcessLog: ((ManagedProcess, Workspace) -> Void)?
    var runTest: ((ManagedProcess, Workspace) -> Void)?
    var runAllTests: ((Workspace) -> Void)?
    var openTestLog: ((ManagedProcess, Workspace) -> Void)?
    var runCheck: ((ManagedProcess, Workspace) -> Void)?
    var openCheckLog: ((ManagedProcess, Workspace) -> Void)?

    /// Which of the optional actions exist, in the order they are declared. This is
    /// the one thing about a section's actions that a card draws (its menus are built
    /// from it), so it is what a card compares to know whether to draw again.
    var offered: [Bool] {
        [renameTerminal != nil, removeTerminal != nil,
         addAgent != nil, addAgentWithArgs != nil, addWorkspace != nil, editWorkspace != nil,
         renameWorkspace != nil, enableConfigSync != nil, removeWorkspace != nil,
         applyConfig != nil,
         startProcess != nil, stopProcess != nil, restartProcess != nil, killProcess != nil,
         openProcessLog != nil, runTest != nil, runAllTests != nil, openTestLog != nil,
         runCheck != nil, openCheckLog != nil]
    }
}

/// One of the actions the control channel has a method for, as far as a failure has
/// to name it: the six of a `SectionActions`, and the refresh of git state, which is
/// the sidebar's own button and no card's.
enum SectionAction: Equatable, CaseIterable, Sendable {
    case openTerminal, openClaude, activate, restart, stop, close, refreshGit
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
    func run<T>(_ work: @MainActor () async throws -> T) async throws -> T {
        guard !isBusy else { throw SectionActionFailure.busy }
        isBusy = true
        abandoned = false
        defer {
            isBusy = false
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

    /// The six actions on a `WorkspaceStore`, and no other: what a section of another
    /// Mac can do.
    ///
    /// Each is awaited through `busy`, so one at a time per section. Each names its
    /// row or its workspace by id and reads nothing else from what it is handed, so a
    /// card that was not drawn again acts on the right row all the same.
    ///
    /// - Parameter failed: called once for an action that threw, before the error is
    ///   thrown on, with what the store threw: a `ControlError`. Not called for an
    ///   action that was not started because the section was busy.
    static func six(on store: WorkspaceStore, busy: SectionBusy,
                    failed: @escaping @MainActor (SectionAction, any Error) -> Void) -> SectionActions {
        @MainActor func run<T>(_ action: SectionAction,
                               _ work: @MainActor () async throws -> T) async throws -> T {
            do {
                return try await busy.run(work)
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
            openTerminal: { workspace in
                try await run(.openTerminal) {
                    try await store.openTerminal(in: workspace.id, kind: RowKind.terminal)
                }
            },
            openClaude: { workspace in
                try await run(.openClaude) {
                    try await store.openTerminal(in: workspace.id, kind: RowKind.claude)
                }
            },
            activate: { row, _ in
                try await run(.activate) { try named(await store.activate(terminal: row.id)) }
            },
            restart: { row, _ in
                try await run(.restart) { try named(await store.restart(terminal: row.id)) }
            },
            stop: { row, _ in try await run(.stop) { try await store.stop(terminal: row.id) } },
            close: { row, _ in try await run(.close) { try await store.close(terminal: row.id) } })
    }
}

/// Why one of the six actions was not made at all. Every other failure is a
/// `ControlError`, the server's or the store's.
enum SectionActionFailure: Error, Equatable {
    /// The section is busy with another action, and this one was not started.
    /// Nothing shows it.
    case busy
}

/// What an awaited action means for the pane once it answers.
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
    /// are used in. The other three mean nothing for it: a restart keeps the row, and
    /// a row that was stopped or closed is seen in the section's state.
    ///
    /// **Activate.** A row with a running session is selected at once, and the action
    /// is made after it: its answer is not needed to show the row. Any other row has
    /// nothing to show yet, so the action is awaited and the row selected when it has
    /// answered (`RowTap.rule`). A failed activation throws as it did, and after the
    /// second kind selects nothing.
    ///
    /// **Open.** The row the answer names is selected.
    ///
    /// Whatever is selected after an answer is selected only when the pane still
    /// shows what it showed when the action was started (`RemoteActivation.shows`).
    ///
    /// - Parameter source: the section the rows belong to.
    /// - Parameter selection: what the pane shows, asked when it is needed.
    /// - Parameter storeIsCurrent: whether the section still acts on the store these
    ///   actions were made on.
    /// - Parameter show: puts a row in the pane.
    func selecting(in source: SectionSource,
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
        return actions
    }
}

extension SectionActions {
    /// These actions, with what four of them mean for the pane when the rows are
    /// this Mac's own. A local terminal is still selected by its session
    /// (`PaneSelection.local`), so this is not `selecting(in:)`, which selects a row.
    ///
    /// The rules are the ones the local section had while its actions called
    /// `ProjectStore`, where the core asked for the terminal to be shown. The control
    /// channel shows nothing on the Mac that serves, so the window now asks itself:
    ///
    /// **Activate.** Whatever covers the terminal is taken away at once, before
    /// anything is awaited: the row tapped may be the one the pane had all along, and
    /// then no selection changes to uncover it. A row with a running session is shown
    /// at once as well (`RowTap.rule`). The session the answer names is shown when it
    /// arrives, which for a row that had to be started is the first there is to show.
    ///
    /// **Open.** The session the answer names is shown.
    ///
    /// **Restart.** The session the answer names is shown, whichever terminal the
    /// pane had: a restart always ended with the pane on the restarted row.
    ///
    /// A stop and a close mean nothing here. What the pane shows after a close of
    /// the terminal on screen is still the core's choice.
    ///
    /// Nothing is shown for an action that threw. And a tap that comes while the
    /// section is busy touches nothing at all: its `activate` would not be sent, so
    /// the pane must not move for it either. It throws `busy`, which nothing shows.
    ///
    /// What is shown after an answer is shown whatever the pane has by then, as it
    /// was when the core asked for it. The rule a remote section has
    /// (`RemoteActivation.shows`) comes to local rows with selection by row.
    ///
    /// - Parameter isBusy: whether an action of the section is under way
    ///   (`SectionBusy.isBusy`).
    /// - Parameter uncover: takes away what covers the local terminal
    ///   (`PaneRouter.localTerminalActivated`).
    /// - Parameter show: puts a session of this Mac in the pane
    ///   (`TerminalSelection.show`).
    func showingLocally(isBusy: @escaping @MainActor () -> Bool,
                        uncover: @escaping @MainActor () -> Void,
                        show: @escaping @MainActor (String) -> Void) -> SectionActions {
        @MainActor func opening(_ open: @escaping (Workspace) async throws -> TerminalOpenResult)
            -> (Workspace) async throws -> TerminalOpenResult {
            { workspace in
                let opened = try await open(workspace)
                show(opened.session)
                return opened
            }
        }
        var actions = self
        let activate = self.activate
        let restart = self.restart
        actions.activate = { row, workspace in
            guard !isBusy() else { throw SectionActionFailure.busy }
            uncover()
            if RowTap.rule(for: row) == .showThenActivate { show(row.session) }
            let session = try await activate(row, workspace)
            show(session)
            return session
        }
        actions.restart = { row, workspace in
            let session = try await restart(row, workspace)
            show(session)
            return session
        }
        actions.openTerminal = opening(openTerminal)
        actions.openClaude = opening(openClaude)
        return actions
    }

    /// The six actions of this Mac's own section: requests on the local store
    /// (`six`), with what they mean for this window's pane (`showingLocally`).
    /// Nothing here knows `ProjectStore`: the core is asked over the channel, and
    /// answers there.
    static func local(on store: WorkspaceStore, busy: SectionBusy,
                      failed: @escaping @MainActor (SectionAction, any Error) -> Void,
                      uncover: @escaping @MainActor () -> Void,
                      show: @escaping @MainActor (String) -> Void) -> SectionActions {
        six(on: store, busy: busy, failed: failed)
            .showingLocally(isBusy: { busy.isBusy }, uncover: uncover, show: show)
    }
}

/// Rows of this Mac's own section, for the two things that reach a row from outside
/// its card: the pane's stopped screen, which knows a session, and a tapped
/// notification, which knows a row's id.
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

    /// A row the core has and no state of the local store has carried yet, as far as
    /// an action needs it: its id. It has no session to show, so a tap on it is one
    /// that activates first (`RowTap.rule`).
    static func unseen(_ terminal: UUID, workspace: UUID,
                       name: String) -> (row: TerminalRow, workspace: Workspace) {
        (TerminalRow(id: terminal, session: "", label: "", kind: RowKind.terminal,
                     running: false, exited: false, needsAttention: false),
         Workspace(id: workspace, name: name, terminals: []))
    }

    /// What the stopped screen's Restart says when the session it names is no row's
    /// in the local store's state.
    static let noRow = ControlError(code: ControlErrorCode.notFound,
                                    message: "The terminal is not in the sidebar's list. Try again in a moment.")
}
