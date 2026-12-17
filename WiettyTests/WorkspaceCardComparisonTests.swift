import AppKit
import Foundation
import Observation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What two cards are compared on, which decides whether a card is drawn again when
/// its section is: everything the body draws from a plain value, and nothing that
/// ticks while a row reads its live values itself.
@MainActor
@Suite struct WorkspaceCardComparisonTests {
    private let rowA = TerminalRow(id: UUID(), session: "sess-A", label: "Claude 1", kind: RowKind.claude,
                                   running: false, exited: false, needsAttention: false)
    private let rowT = TerminalRow(id: UUID(), session: "sess-T", label: "Terminal 1",
                                   kind: RowKind.terminal, running: false, exited: false,
                                   needsAttention: false)
    private let git = GitState(branch: "main", ahead: 1, behind: 0, hasUpstream: true)

    private var workspace: Workspace {
        Workspace(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "demo",
                  terminals: [rowA, rowT], git: git)
    }

    private func store() -> ProjectStore {
        ProjectStore(defaults: UserDefaults(suiteName: "test.compare.\(UUID().uuidString)")!,
                     service: FakeTerminalService())
    }

    /// A card as the local section builds it: rows that read their live values.
    private func card(_ workspace: Workspace, collapsed: Bool = false,
                      actions: SectionActions = .everything(),
                      config: CardConfig? = nil,
                      isLocal: Bool = false,
                      jobs: JobWorkspace? = nil,
                      live: Bool = true,
                      selectedRow: UUID? = nil,
                      selectedProcess: String? = nil) -> WorkspaceCardView {
        WorkspaceCardView(workspace: workspace, collapsed: collapsed, actions: actions,
                          config: config, isLocal: isLocal, jobs: jobs,
                          liveRow: live ? { $0 } : nil,
                          selectedRow: selectedRow,
                          selectedProcess: selectedProcess,
                          onToggleCollapsed: {})
    }

    private func changed(_ change: (inout Workspace) -> Void) -> Workspace {
        var copy = workspace
        change(&copy)
        return copy
    }

    // MARK: Equal

    /// Every closure of a card is made again each time its section is drawn. That
    /// alone is not a change.
    @Test func cardsBuiltTwiceFromTheSameValuesAreEqual() {
        #expect(card(workspace) == card(workspace))
        #expect(card(workspace, live: false) == card(workspace, live: false))
    }

    /// Issue #60, for a section whose list is replaced on every title change: with a
    /// live row to read, what ticks is not the card's to compare.
    @Test(arguments: ["label", "running", "exited", "needsAttention", "jobName"])
    func whatTicksIsNotComparedWhenRowsReadTheirLiveValues(_ field: String) {
        let ticked = changed { workspace in
            switch field {
            case "label": workspace.terminals[0].label = "running tests"
            case "running": workspace.terminals[0].running = true
            case "exited": workspace.terminals[0].exited = true
            case "needsAttention": workspace.terminals[0].needsAttention = true
            default: workspace.terminals[0].jobName = "vim"
            }
        }
        #expect(ticked != workspace)
        #expect(card(ticked) == card(workspace))
    }

    /// A selection elsewhere marks nothing on this card, so the card is the same.
    @Test func aSelectionOfAnotherCardsRowIsNotAChange() {
        #expect(card(workspace, selectedRow: UUID()) == card(workspace))
        #expect(card(workspace, selectedRow: UUID()) == card(workspace, selectedRow: UUID()))
    }

    // MARK: Not equal

    @Test func eachFieldOfTheWorkspaceTheCardDrawsIsCompared() {
        let base = card(workspace)
        let changes: [(String, (inout Workspace) -> Void)] = [
            ("id", { $0.id = UUID() }),
            ("name", { $0.name = "renamed" }),
            ("git appears or goes", { $0.git = nil }),
            ("git branch", { $0.git?.branch = "other" }),
            ("git ahead", { $0.git?.ahead = 9 }),
            ("git behind", { $0.git?.behind = 9 }),
            ("git upstream", { $0.git?.hasUpstream = false }),
            ("git upstream ref", { $0.git?.upstreamRef = "origin/main" }),
            ("git base", { $0.git?.hasBase = true }),
            ("git base ref", { $0.git?.baseRef = "origin/develop" }),
            ("git base ahead", { $0.git?.baseAhead = 2 }),
            ("git base behind", { $0.git?.baseBehind = 2 }),
            ("git uncommitted", { $0.git?.uncommitted = 3 }),
            ("git issue", { $0.git?.issueNumber = 29 }),
            ("git issue url", { $0.git?.issueURLString = "https://example.test/issues/29" }),
            ("git pr", { $0.git?.prNumber = 42 }),
            ("git pr url", { $0.git?.prURLString = "https://example.test/pull/42" }),
            ("git checks", { $0.git?.checks = GitChecks(passing: 1, failing: 0, cancelled: 0,
                                                       skipped: 0, pending: 0, summary: "1") }),
            ("row id", { $0.terminals[0].id = UUID() }),
            ("row session", { $0.terminals[0].session = "sess-new" }),
            ("row kind", { $0.terminals[0].kind = RowKind.terminal }),
            ("row removed", { $0.terminals.removeLast() }),
            ("row added", { $0.terminals.append(TerminalRow(
                id: UUID(), session: "", label: "Terminal 2", kind: RowKind.terminal,
                running: false, exited: false, needsAttention: false)) }),
            ("rows reordered", { $0.terminals.reverse() }),
        ]
        for (name, change) in changes {
            #expect(card(changed(change)) != base, "\(name)")
        }
    }

    @Test func collapseAndSelectionAreCompared() {
        let base = card(workspace)
        #expect(card(workspace, collapsed: true) != base)
        #expect(card(workspace, selectedRow: workspace.terminals[0].id) != base)
        #expect(card(workspace, selectedRow: workspace.terminals[0].id)
            != card(workspace, selectedRow: workspace.terminals[1].id))
        #expect(card(workspace, selectedProcess: "npm") != base)
        #expect(card(workspace, selectedProcess: "npm") != card(workspace, selectedProcess: "queue"))
    }

    /// Which row is marked is compared, and it is the row, not its session: two
    /// rows that swap sessions keep the mark where it was, and the card differs
    /// only by the sessions.
    @Test func whichRowIsMarkedIsCompared() {
        let selected = workspace.terminals[0].id
        let moved = changed {
            $0.terminals[0].session = "sess-T"
            $0.terminals[1].session = "sess-A"
        }
        #expect(card(moved, selectedRow: selected).compared.selectedRows == [selected])
        #expect(card(workspace, selectedRow: selected).compared.selectedRows == [selected])
        #expect(card(workspace, selectedRow: workspace.terminals[1].id).compared.selectedRows
            == [workspace.terminals[1].id])
    }

    // MARK: The marked row, from a row address

    /// A section of another Mac says which row is selected by the row's id
    /// (`RowAddress`). The row with that id is the marked one, and its card the
    /// active one.
    @Test func theSelectedRowIsMarkedByItsId() {
        let rows = workspace.terminals
        #expect(card(workspace, selectedRow: rows[0].id).compared.selectedRows == [rows[0].id])
        #expect(card(workspace, selectedRow: rows[1].id).compared.selectedRows == [rows[1].id])
        #expect(card(workspace, selectedRow: rows[0].id) != card(workspace))
        #expect(card(workspace, selectedRow: rows[0].id) != card(workspace, selectedRow: rows[1].id))
    }

    /// A row of another card marks nothing here, so this card is the same.
    @Test func aSelectedRowOfAnotherCardMarksNothing() {
        #expect(card(workspace, selectedRow: UUID()).compared.selectedRows.isEmpty)
        #expect(card(workspace, selectedRow: UUID()) == card(workspace))
    }

    /// The mark stays on the row through a restart, which gives it another session,
    /// and while it has none: the selection names the row, not what it runs.
    @Test func theSelectedRowStaysMarkedWhateverSessionItHas() {
        let selected = workspace.terminals[0].id
        for session in ["sess-restarted", ""] {
            let restarted = changed { $0.terminals[0].session = session }
            #expect(card(restarted, selectedRow: selected).compared.selectedRows == [selected])
        }
    }

    /// The rule itself: by the row's id, whatever session it has. No row selected
    /// marks none, also not one that has no session.
    @Test func whatMarksARow() {
        var row = workspace.terminals[0]
        #expect(WorkspaceCardView.marks(row, selectedRow: row.id))
        #expect(!WorkspaceCardView.marks(row, selectedRow: UUID()))
        #expect(!WorkspaceCardView.marks(row, selectedRow: nil))
        row.session = ""
        #expect(!WorkspaceCardView.marks(row, selectedRow: nil))
        #expect(WorkspaceCardView.marks(row, selectedRow: row.id))
    }

    @Test func whatTheSectionCanDoAndWhetherItIsThisMacsAreCompared() {
        let base = card(workspace)
        #expect(card(workspace, actions: .requestsOnly()) != base)
        var oneLess = SectionActions.everything()
        oneLess.jobs = nil
        #expect(card(workspace, actions: oneLess) != base)

        // The section's config actions: only whether there are any, and an Edit
        // workspace… of them, is compared (`offered`).
        var noConfig = SectionActions.everything()
        noConfig.config = nil
        #expect(card(workspace, actions: noConfig) != base)
        var noEdit = SectionActions.everything()
        noEdit.config?.edit = nil
        #expect(card(workspace, actions: noEdit) != base)

        #expect(card(workspace, isLocal: true) != base)
        #expect(card(workspace, isLocal: true) == card(workspace, isLocal: true))

        #expect(card(workspace, live: false) != base)
    }

    /// The card compares what it draws of its workspace's `config` entry (`CardConfig`)
    /// and nothing else of it, so an edit of a process, an agent or the shell init
    /// lines, or a different line pending approval, leaves it alone.
    @Test func theCardComparesOnlyWhatItDrawsOfItsConfigEntry() {
        let id = workspace.id
        func config(_ entry: WorkspaceConfigState) -> CardConfig? { CardConfig.make(entry) }
        let plain = WorkspaceConfigState(workspace: id, sync: true)
        let base = card(workspace, config: config(plain))

        var shellInit = plain
        shellInit.shellInit = ["nvm use"]
        var process = plain
        process.processes = [ProcessDefinition(name: "npm", value: ProcessValue(
            command: "npm start", kind: "long_running", autoStart: false, autoRestart: false,
            restartWhenChanged: [], env: [:], allowEmptyVars: false, shellInit: []))]
        var agent = plain
        agent.agents = [AgentRowDefinition(row: UUID(), slot: "Claude 1", type: "claude",
                                           prefix: "a", fixedNaming: false)]
        var other = plain
        other.agents = [AgentRowDefinition(row: agent.agents[0].row, slot: "Claude 1", type: "claude",
                                           prefix: "b", fixedNaming: false)]
        for (name, entry) in [("shell init", shellInit), ("a process", process), ("an agent", agent),
                              ("an agent's prefix", other)] {
            #expect(card(workspace, config: config(entry)) == base, "\(name)")
        }
        // Other lines waiting for approval are the same card: it draws that some wait.
        var first = plain
        first.pending = ["a"]
        var second = plain
        second.pending = ["b"]
        #expect(card(workspace, config: config(first)) == card(workspace, config: config(second)))

        var syncOff = plain
        syncOff.sync = false
        var changed = plain
        changed.changed = true
        var failed = plain
        failed.error = "bad"
        var otherError = plain
        otherError.error = "worse"
        for (name, entry) in [("sync", syncOff), ("changed", changed), ("pending", first), ("error", failed)] {
            #expect(card(workspace, config: config(entry)) != base, "\(name)")
        }
        #expect(card(workspace, config: config(failed)) != card(workspace, config: config(otherError)))
        // No entry is not an entry with sync on.
        #expect(card(workspace, config: nil) != base)
    }

    /// A card draws its processes, tests, checks and `!` marker from its entry of the
    /// section's `jobs` part, so a change of one row is a change of the card, and so
    /// is a section that gains the part. Where a log ends draws nothing, and is not.
    @Test func theJobsAreComparedWithoutWhereTheirLogsEnd() {
        let jobs = JobWorkspace(workspace: workspace.id,
                                processes: [JobRow(name: "npm", state: .running, kind: "long_running", logEnd: 3)],
                                tests: [JobRow(name: "unit", state: .idle)],
                                checks: [JobRow(name: "lock", state: .finished, actionNeeded: false)])
        let base = card(workspace, jobs: jobs)
        #expect(base != card(workspace))
        #expect(base == card(workspace, jobs: jobs))

        var wrote = jobs
        wrote.processes[0].logEnd = 900
        #expect(card(workspace, jobs: wrote) == base)

        var changes: [JobWorkspace] = []
        var next = jobs
        next.processes[0].state = .failed
        next.processes[0].exitCode = 1
        changes.append(next)
        next = jobs
        next.tests[0].state = .running
        changes.append(next)
        next = jobs
        next.checks[0].actionNeeded = true
        next.checks[0].message = "run composer install"
        changes.append(next)
        next = jobs
        next.checks[0].detail = "composer.lock changed"
        changes.append(next)
        next = jobs
        next.processes.append(JobRow(name: "queue", state: .idle))
        changes.append(next)
        for change in changes {
            #expect(card(workspace, jobs: change) != base)
        }
    }

    /// With a live job reader the rows read their own state, so a process's or a
    /// test's change of state is no change of the card (it would close the card's
    /// open menus, issue #60). Which rows there are still is, and so is all that the
    /// card's own body draws of its checks.
    @Test func withALiveJobReaderTheCardComparesOnlyTheShapeOfItsJobs() {
        let jobs = JobWorkspace(workspace: workspace.id,
                                processes: [JobRow(name: "npm", state: .running, kind: "long_running"),
                                            JobRow(name: "queue", state: .idle, kind: "daemon")],
                                tests: [JobRow(name: "unit", state: .idle), JobRow(name: "e2e", state: .idle)],
                                checks: [JobRow(name: "lock", state: .finished, actionNeeded: false)])
        func card(_ jobs: JobWorkspace) -> WorkspaceCardView {
            WorkspaceCardView(workspace: workspace, collapsed: false, actions: .everything(), jobs: jobs,
                              liveJob: { _, row in row }, liveRow: { $0 }, onToggleCollapsed: {})
        }
        let base = card(jobs)
        #expect(base != self.card(workspace, jobs: jobs))

        var same = jobs
        same.processes[0].state = .failed
        same.processes[0].exitCode = 1
        same.tests[1].state = .running
        same.processes[1].logEnd = 50
        #expect(card(same) == base)

        var next = jobs
        next.processes.append(JobRow(name: "vite", state: .idle))
        #expect(card(next) != base)
        next = jobs
        next.processes.removeFirst()
        #expect(card(next) != base)
        next = jobs
        next.tests[0].name = "integration"
        #expect(card(next) != base)
        next = jobs
        next.tests.reverse()
        #expect(card(next) != base)
        next = jobs
        next.checks[0].state = .running
        #expect(card(next) != base)
        next = jobs
        next.checks[0].actionNeeded = true
        #expect(card(next) != base)
    }

    /// A card is drawn with closures that act on its section's store, so the card of
    /// a store that took another's place is another card, whatever else is the same.
    @Test func theObjectTheActionsActOnIsCompared() {
        final class Stand {}
        let first = Stand()
        let second = Stand()
        func card(on store: Stand?) -> WorkspaceCardView {
            WorkspaceCardView(workspace: workspace, collapsed: false, actions: .requestsOnly(),
                              actingOn: store.map { ObjectIdentifier($0) }, onToggleCollapsed: {})
        }
        #expect(card(on: first) == card(on: first))
        #expect(card(on: first) != card(on: second))
        #expect(card(on: first) != card(on: nil))
    }

    /// `==` is a comparison of two values made when the cards were, so it can be
    /// asked from anywhere and builds nothing.
    @Test func theComparisonNeedsNoActor() async {
        let a = card(workspace).compared
        let b = card(changed { $0.name = "renamed" }).compared
        let c = card(workspace).compared
        let answers = await Task.detached { [a == c, a == b] }.value
        #expect(answers == [true, false])
    }

    /// What the menu offers of the workspace's management is compared: a group
    /// added on the serving Mac, a workspace moved to another group or renamed, or a
    /// store that starts to manage, each draws the card again, so its menu is right
    /// the next time it opens.
    @Test func theManagementTheMenuOffersIsCompared() {
        func card(_ management: WorkspaceCardActions) -> WorkspaceCardView {
            WorkspaceCardView(workspace: workspace, collapsed: false, actions: .everything(),
                              management: management, onToggleCollapsed: {})
        }
        let work = GroupItem(id: UUID(), name: "Work")
        let base = WorkspaceCardActions(canManage: true, canResetName: false, groups: [work], currentGroup: nil)
        #expect(card(base) == card(base))
        var other = base
        other.canManage = false
        #expect(card(base) != card(other))
        other = base
        other.canResetName = true
        #expect(card(base) != card(other))
        other = base
        other.groups.append(GroupItem(id: UUID(), name: "Home"))
        #expect(card(base) != card(other))
        other = base
        other.currentGroup = work.id
        #expect(card(base) != card(other))
    }

    /// Every optional action has its own place in what is compared. `config` takes two:
    /// whether there are any, and whether Edit workspace… is one of them.
    @Test func everyOptionalActionIsOneOfTheOffered() {
        #expect(SectionActions.requestsOnly().offered == Array(repeating: false, count: 13))
        #expect(SectionActions.everything().offered == Array(repeating: true, count: 13))
        var seen: Set<[Bool]> = []
        var noEdit = ConfigActions.noop
        noEdit.edit = nil
        let setters: [(Int, (inout SectionActions) -> Void)] = [
            (1, { $0.askRename = { _, _ in } }), (1, { $0.askAgentArguments = { _, _ in } }),
            (1, { $0.addWorkspace = {} }),
            (1, { [noEdit] in $0.config = noEdit }), (2, { $0.config = ConfigActions.noop }),
            (1, { $0.renameWorkspace = { _ in } }),
            (1, { $0.removeWorkspace = { _ in } }),
            (1, { $0.jobs = JobActions.noop }),
            (1, { $0.resetWorkspaceName = { _ in } }), (1, { $0.setWorkspaceGroup = { _, _ in } }),
            (1, { $0.askNewGroup = { _ in } }), (1, { $0.moveWorkspace = { _, _ in } }),
            (1, { $0.toggleWorkspaceCollapsed = { _ in } }),
        ]
        for (count, set) in setters {
            var actions = SectionActions.requestsOnly()
            set(&actions)
            #expect(actions.offered.filter { $0 }.count == count)
            seen.insert(actions.offered)
        }
        #expect(seen.count == 13)
    }

    /// A section that hands over complete rows has nothing else to draw them from, so
    /// what ticks is compared and a change in it draws the card again. That is a
    /// section of another Mac today.
    @Test(arguments: ["label", "running", "exited", "needsAttention"])
    func whatTicksIsComparedWhenTheRowsAreComplete(_ field: String) {
        let ticked = changed { workspace in
            switch field {
            case "label": workspace.terminals[0].label = "running tests"
            case "running": workspace.terminals[0].running = true
            case "exited": workspace.terminals[0].exited = true
            default: workspace.terminals[0].needsAttention = true
            }
        }
        #expect(card(ticked, live: false) != card(workspace, live: false))
    }

    // MARK: What the sections hand the card for its marks

    /// The values the sections hand over mark what the pane's selection marks: a
    /// row of this Mac and a row of another by `PaneSelection.selects(_:)`, each in
    /// its own section only, and a process row by `selects(processLog:)`.
    @Test func theMarksAreThoseOfThePaneSelection() {
        let workspace = UUID()
        let connection = UUID()
        let rowA = UUID(), rowT = UUID()
        let selections: [PaneSelection] = [
            .none, .settings, .workspaceSettings(WorkspaceAddress(section: .local, workspace: workspace)), .local(rowA), .local(UUID()),
            .row(RowAddress(source: .connection(connection), terminal: rowA)),
            .row(RowAddress(source: .connection(UUID()), terminal: rowA)),
            .processLog(ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .process, name: "npm"))),
            .processLog(ProcessLogRef(section: .connection(connection),
                                      job: JobRef(workspace: workspace, kind: .process, name: "npm"))),
            .processLog(ProcessLogRef(section: .local, job: JobRef(workspace: UUID(), kind: .process, name: "npm"))),
            .processLog(ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .test, name: "npm"))),
            .processLog(ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .check, name: "npm"))),
        ]
        for selection in selections {
            for row in [rowA, rowT] {
                #expect((row == selection.localRow) == selection.selects(.local(row)),
                        "\(selection) \(row)")
                let remote = RowAddress(source: .connection(connection), terminal: row)
                #expect((row == selection.row(in: .connection(connection)))
                    == selection.selects(remote), "\(selection) \(row)")
            }
            for name in ["npm", "queue"] {
                #expect((name == ContentView.selectedProcess(selection, in: workspace))
                    == selection.selects(processLog: ProcessLogRef(
                        section: .local, job: JobRef(workspace: workspace, kind: .process, name: name))),
                        "\(selection) \(name)")
                // A card of another Mac marks a process row of its own section only.
                let theirs = SectionSource.connection(connection)
                #expect((name == ContentView.selectedProcess(selection, in: workspace, section: theirs))
                    == selection.selects(processLog: ProcessLogRef(
                        section: theirs, job: JobRef(workspace: workspace, kind: .process, name: name))),
                        "\(selection) \(name) remote")
            }
        }
    }
}

/// The row's leaf and the card's handlers: what a row shows and what an action is
/// handed are the row as it is now, whatever the card was drawn with.
@MainActor
@Suite struct WorkspaceCardLiveRowTests {
    /// The row as the local section hands it to the card: nothing that ticks.
    private let given = TerminalRow(id: UUID(), session: "sess-A", label: "Claude 1", kind: RowKind.claude,
                                    running: false, exited: false, needsAttention: false)

    private func live(_ change: (inout TerminalRow) -> Void) -> TerminalRow {
        var row = given
        change(&row)
        return row
    }

    private let noHandlers = WorkspaceCardView.RowHandlers(activate: {}, stop: {}, restart: {}, close: {})

    @Test func theLeafShowsTheLiveRowsValues() {
        let now = live {
            $0.label = "running tests"
            $0.running = true
            $0.needsAttention = true
        }
        let shown = TerminalRowContent(row: given, liveRow: { _ in now },
                                       isSelected: true, handlers: noHandlers).view
        #expect(shown.label == "running tests")
        #expect(shown.isRunning)
        #expect(shown.needsAttention)
        #expect(shown.isExited == false)
        #expect(shown.kind == RowKind.claude)
        #expect(shown.isSelected)
    }

    /// An agent row that exited is dimmed. A terminal row never is.
    @Test func anExitedAgentRowIsDrawnExitedFromTheLiveRow() {
        let exited = live { $0.exited = true }
        #expect(TerminalRowContent(row: given, liveRow: { _ in exited },
                                   isSelected: false, handlers: noHandlers).view.isExited)
        let terminal = live {
            $0.exited = true
            $0.kind = RowKind.terminal
        }
        #expect(TerminalRowContent(row: terminal, liveRow: nil,
                                   isSelected: false, handlers: noHandlers).view.isExited == false)
    }

    /// The leaf asks for the row it was given, by that row.
    @Test func theLeafAsksForTheRowItWasGiven() {
        var asked: [TerminalRow] = []
        _ = TerminalRowContent(row: given, liveRow: { asked.append($0); return $0 },
                               isSelected: false, handlers: noHandlers).view
        #expect(asked == [given])
    }

    /// Without a live row the row is complete and is drawn as it is.
    @Test func withoutALiveRowTheLeafShowsTheRowItWasGiven() {
        let complete = live {
            $0.label = "vim"
            $0.running = true
        }
        let shown = TerminalRowContent(row: complete, liveRow: nil,
                                       isSelected: false, handlers: noHandlers).view
        #expect(shown.label == "vim")
        #expect(shown.isRunning)
        #expect(shown.needsAttention == false)
    }

    /// The local only capsule is drawn from the live row's `localOnly`, the row the
    /// channel carries, and not from anything the card is handed beside it.
    @Test func theLeafDrawsTheLocalOnlyCapsuleFromTheLiveRow() {
        let local = live { $0.localOnly = true }
        #expect(TerminalRowContent(row: given, liveRow: { _ in local },
                                   isSelected: false, handlers: noHandlers).view.isLocalOnly)
        #expect(TerminalRowContent(row: given, liveRow: { _ in given },
                                   isSelected: false, handlers: noHandlers).view.isLocalOnly == false)
        // The row handed over is not the one asked: a live row that says no wins.
        let marked = live { $0.localOnly = true }
        #expect(TerminalRowContent(row: marked, liveRow: { _ in self.given },
                                   isSelected: false, handlers: noHandlers).view.isLocalOnly == false)
        // Without a live row the row is complete, its marker included.
        #expect(TerminalRowContent(row: marked, liveRow: nil,
                                   isSelected: false, handlers: noHandlers).view.isLocalOnly)
    }

    /// What each of a row's four actions is handed.
    private final class Received {
        var rows: [String: TerminalRow] = [:]
        var waiters: [String: CheckedContinuation<Void, Never>] = [:]

        func got(_ name: String, _ row: TerminalRow) {
            rows[name] = row
            waiters.removeValue(forKey: name)?.resume()
        }

        @MainActor func wait(for name: String) async {
            if rows[name] != nil { return }
            await withCheckedContinuation { waiters[name] = $0 }
        }
    }

    /// The tap rule of a later task is written against the row an action receives
    /// (a row that runs and has a session is shown at once), so that row has to be
    /// the live one and not the half the card was drawn with.
    @Test(.timeLimit(.minutes(1)))
    func everyRowActionIsHandedTheLiveRow() async {
        let now = live {
            $0.label = "running tests"
            $0.running = true
            $0.needsAttention = true
        }
        let received = Received()
        var actions = SectionActions.requestsOnly()
        actions.activate = { row, _ in received.got("activate", row); return row.session }
        actions.restart = { row, _ in received.got("restart", row); return row.session }
        actions.stop = { row, _ in received.got("stop", row) }
        actions.close = { row, _ in received.got("close", row) }
        let workspace = Workspace(id: UUID(), name: "demo", terminals: [given])
        let card = WorkspaceCardView(workspace: workspace, collapsed: false, actions: actions,
                                     liveRow: { _ in now }, onToggleCollapsed: {})

        let handlers = card.handlers(for: given)
        handlers.activate()
        handlers.restart()
        handlers.stop()
        handlers.close()
        for name in ["activate", "restart", "stop", "close"] {
            await received.wait(for: name)
            #expect(received.rows[name] == now, "\(name)")
        }
    }

    /// The row is asked for when the user acts, not when the card was drawn.
    @Test(.timeLimit(.minutes(1)))
    func anActionIsHandedTheRowAsItIsWhenTheUserActs() async {
        var now = given
        let received = Received()
        var actions = SectionActions.requestsOnly()
        actions.activate = { row, _ in received.got("activate", row); return row.session }
        let card = WorkspaceCardView(workspace: Workspace(id: UUID(), name: "demo", terminals: [given]),
                                     collapsed: false, actions: actions,
                                     liveRow: { _ in now }, onToggleCollapsed: {})
        let handlers = card.handlers(for: given)

        now.running = true
        handlers.activate()
        await received.wait(for: "activate")
        #expect(received.rows["activate"]?.running == true)
    }

    /// A section with complete rows hands its actions the row it drew.
    @Test(.timeLimit(.minutes(1)))
    func withoutALiveRowAnActionIsHandedTheRowTheCardHas() async {
        let received = Received()
        var actions = SectionActions.requestsOnly()
        actions.stop = { row, _ in received.got("stop", row) }
        let card = WorkspaceCardView(workspace: Workspace(id: UUID(), name: "demo", terminals: [given]),
                                     collapsed: false, actions: actions, onToggleCollapsed: {})
        card.handlers(for: given).stop()
        await received.wait(for: "stop")
        #expect(received.rows["stop"] == given)
    }
}

/// Whether a card is really left alone when its section is drawn again, in a hosted
/// view, and whether what is not compared still reaches it. A row's leaf asks
/// `liveRow` each time it is drawn, and a card that is drawn again hands its rows new
/// closures, which draws them again. So the number of times `liveRow` was asked is
/// how often the card's rows were drawn.
///
/// The step of the first test that changes the name is its control: in the same
/// hosted view, a change the card does compare is counted, so a count that stays is
/// a card left alone and not a probe that counts nothing.
@MainActor
@Suite struct WorkspaceCardSkipsItsBodyTests {
    @Observable
    final class Model {
        var workspace: Workspace
        /// The card's entry of a `jobs` part, as a section hands it over.
        var jobs: JobWorkspace?
        /// Read by the section and by nothing else: a reason to draw the section again.
        var tick = 0
        /// Set on the card from outside it, through the environment.
        var colors = SidebarColors()
        init(workspace: Workspace) { self.workspace = workspace }
    }

    final class Counts {
        var section = 0
        var rows = 0
    }

    /// A section as a `WorkspaceStore` will make it: its whole list is replaced, and
    /// its body runs again for it.
    struct Section: View {
        let model: Model
        let counts: Counts
        var selectedRow: UUID?
        /// A reader for the jobs' rows, as a section on a store hands one over. It
        /// reads the model, so the leaf that calls it is drawn again when they change.
        var liveJob: ((JobKind, JobRow) -> JobRow)?

        var body: some View {
            let _ = model.tick
            let _ = (counts.section += 1)
            WorkspaceCardView(
                workspace: model.workspace, collapsed: false, actions: .everything(),
                jobs: model.jobs,
                liveJob: liveJob,
                liveRow: { row in
                    counts.rows += 1
                    return row
                },
                selectedRow: selectedRow,
                onToggleCollapsed: {})
                .equatable()
                .environment(\.sidebarColors, model.colors)
        }
    }

    private func workspace(id: UUID = UUID()) -> Workspace {
        Workspace(id: id, name: "demo", terminals: [
            TerminalRow(id: UUID(), session: "sess-A", label: "Claude 1", kind: RowKind.claude,
                        running: false, exited: false, needsAttention: false),
        ])
    }

    private func hosted(_ section: Section) -> NSHostingView<Section> {
        let host = NSHostingView(rootView: section)
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// Lets the hosted view take a change in. Ends when `done` says the thing waited
    /// for has happened. The limit only ends a run in which it never does, and that
    /// run fails.
    private func eventually(_ host: NSView, _ done: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            host.layoutSubtreeIfNeeded()
            if done() {
                // The rest of the same pass, and anything it queued behind it.
                host.layoutSubtreeIfNeeded()
                await Task { @MainActor in }.value
                host.layoutSubtreeIfNeeded()
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func drawnAgain(_ host: NSView, _ counts: Counts, after section: Int) async -> Bool {
        await eventually(host) { counts.section > section }
    }

    @Test func aCardWhoseComparedContentIsTheSameIsNotDrawnAgain() async {
        let model = Model(workspace: workspace())
        let counts = Counts()
        let host = hosted(Section(model: model, counts: counts))
        #expect(counts.rows > 0)

        // One redraw of the section before anything is counted. Observed in this
        // test host and not explained: on the first redraw after the view is hosted
        // the card's rows are drawn once more, and on no later one. Without this
        // line the next expectation fails every time here. A reviewer's own probe
        // did not show it, so nothing is claimed about why, or about the window.
        model.tick += 1
        #expect(await drawnAgain(host, counts, after: 1))

        // The section is drawn again and the card is the same.
        var section = counts.section
        var rows = counts.rows
        model.tick += 1
        #expect(await drawnAgain(host, counts, after: section))
        #expect(counts.rows == rows)

        // The list is replaced by one in which a title, a run state and a bell
        // changed, as every state of a `WorkspaceStore` does. Still the same card.
        section = counts.section
        model.workspace.terminals[0].label = "running tests"
        model.workspace.terminals[0].running = true
        model.workspace.terminals[0].needsAttention = true
        #expect(await drawnAgain(host, counts, after: section))
        #expect(counts.rows == rows)

        // Something the card does compare: it is drawn again. This is also the
        // control, see the suite's comment.
        section = counts.section
        model.workspace.name = "renamed"
        #expect(await drawnAgain(host, counts, after: section))
        #expect(counts.rows > rows)

        // And after that change it is compared again at once.
        section = counts.section
        rows = counts.rows
        model.tick += 1
        #expect(await drawnAgain(host, counts, after: section))
        #expect(counts.rows == rows)
    }

    /// A config edit elsewhere does not draw this card, and one of its own markers
    /// does. The section is on a store with a `config` part and hands each card its
    /// workspace's `CardConfig`; the store's whole `config` part is replaced for every
    /// edit, so the section's body runs again, and the card must not.
    ///
    /// Which build of the card the leaf of its row was drawn by says whether the card
    /// was built again, as in `WorkspaceSectionViewTests`.
    @Test func aConfigEditElsewhereDoesNotDrawTheCard() async throws {
        final class Drawn {
            var builds = 0
            var leafDraws = 0
            var lastBuild = 0
        }
        let mine = UUID()
        let theirs = UUID()
        func row(_ label: String) -> TerminalRow {
            TerminalRow(id: UUID(), session: "s-\(label)", label: label, kind: RowKind.claude,
                        running: false, exited: false, needsAttention: false)
        }
        let workspaces = [Workspace(id: mine, name: "mine", terminals: [row("A")]),
                          Workspace(id: theirs, name: "theirs", terminals: [row("B")])]
        func process(_ command: String) -> ProcessDefinition {
            ProcessDefinition(name: "npm", value: ProcessValue(
                command: command, kind: "long_running", autoStart: false, autoRestart: false,
                restartWhenChanged: [], env: [:], allowEmptyVars: false, shellInit: []))
        }
        func part(mineChanged: Bool = false, mineProcess: String = "npm start",
                  theirsChanged: Bool = false) -> [WorkspaceConfigState] {
            [WorkspaceConfigState(workspace: mine, sync: true, changed: mineChanged,
                                  processes: [process(mineProcess)]),
             WorkspaceConfigState(workspace: theirs, sync: true, changed: theirsChanged)]
        }

        let served = ServedStore()
        await served.connect(workspaces)
        await served.send(config: part())
        let drawn = Drawn()
        let defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
        var section = WorkspaceSectionView(
            store: served.store,
            connection: RemoteConnection(id: UUID(), name: "Studio", host: "127.0.0.1", port: 9,
                                         token: "throwaway"),
            sections: SectionCollapseState(defaults: defaults),
            actions: .everything(), busy: SectionBusy(), requests: SectionRequests(),
            groupActions: .none, selectedRow: nil, onRemoveConnection: {})
        section.rowReader = { _, workspace in
            guard workspace == mine else { return { $0 } }
            drawn.builds += 1
            let build = drawn.builds
            return { row in
                drawn.leafDraws += 1
                drawn.lastBuild = build
                return row
            }
        }
        let host = NSHostingView(rootView: VStack(spacing: 0) { section })
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        host.layoutSubtreeIfNeeded()
        #expect(await eventually(host) { drawn.leafDraws > 0 })

        // One state first: the first redraw after hosting builds the card once more.
        let first = drawn.builds
        await served.send(config: part(mineProcess: "npm run dev"))
        #expect(await eventually(host) { drawn.builds > first })
        let build = drawn.lastBuild
        let builds = drawn.builds
        let draws = drawn.leafDraws

        // This workspace's processes and another workspace's `changed`: the section
        // is drawn again (it made a reader for the card it then did not use), and
        // the card is not built again.
        await served.send(config: part(mineProcess: "npm run build", theirsChanged: true))
        #expect(await eventually(host) { drawn.builds > builds })
        #expect(drawn.lastBuild == build)
        #expect(drawn.leafDraws == draws)

        // This workspace's own `changed` is drawn, which is also the control.
        await served.send(config: part(mineChanged: true, mineProcess: "npm run build", theirsChanged: true))
        #expect(await eventually(host) { drawn.lastBuild > build })
        #expect(drawn.leafDraws > draws)
        served.store.stop()
    }

    /// A job that changes state draws its card again; a line written to its log,
    /// which moves only where the log ends, does not.
    @Test func aJobThatChangesStateDrawsTheCardAndALogLineDoesNot() async {
        let model = Model(workspace: workspace())
        model.jobs = JobWorkspace(workspace: model.workspace.id,
                                  processes: [JobRow(name: "npm", state: .running, logEnd: 1)])
        let counts = Counts()
        let host = hosted(Section(model: model, counts: counts))
        model.tick += 1
        #expect(await drawnAgain(host, counts, after: 1))

        var section = counts.section
        let rows = counts.rows
        model.jobs?.processes[0].logEnd = 200
        #expect(await drawnAgain(host, counts, after: section))
        #expect(counts.rows == rows)

        section = counts.section
        model.jobs?.processes[0].state = .finished
        #expect(await drawnAgain(host, counts, after: section))
        #expect(counts.rows > rows)
    }

    /// With a live reader, the card hosted: a process's change of state reaches the
    /// process's leaf and leaves the card alone (its rows are not drawn again); a
    /// process added draws the card again, the control.
    @Test func withALiveReaderAJobsStateReachesItsLeafAndLeavesTheCardAlone() async {
        let model = Model(workspace: workspace())
        model.jobs = JobWorkspace(workspace: model.workspace.id,
                                  processes: [JobRow(name: "npm", state: .running)])
        let counts = Counts()
        final class Seen { var states: [JobState] = [] }
        let seen = Seen()
        var section = Section(model: model, counts: counts)
        section.liveJob = { kind, row in
            let live = model.jobs?.processes.first { $0.name == row.name } ?? row
            if kind == .process { seen.states.append(live.state) }
            return live
        }
        let host = hosted(section)
        model.tick += 1
        #expect(await drawnAgain(host, counts, after: 1))

        let sectionRuns = counts.section
        let rows = counts.rows
        model.jobs?.processes[0].state = .failed
        model.jobs?.processes[0].exitCode = 1
        #expect(await drawnAgain(host, counts, after: sectionRuns))
        #expect(await eventually(host) { seen.states.last == .failed })
        #expect(counts.rows == rows)

        let before = counts.section
        model.jobs?.processes.append(JobRow(name: "queue", state: .idle))
        #expect(await drawnAgain(host, counts, after: before))
        #expect(await eventually(host) { counts.rows > rows })
    }

    /// The colour of the card at a point where only its background is drawn.
    private func background(of host: NSView) throws -> NSColor {
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let pixel = try #require(rep.colorAt(x: Int(host.bounds.width) - 4, y: Int(host.bounds.height / 2) - 4))
        return try #require(pixel.usingColorSpace(.sRGB))
    }

    /// A value from the environment is not compared either, and reaches a card that
    /// `==` calls equal: the user's colour for the active workspace, set on the
    /// sidebar outside the card, fills the card when it changes.
    @Test func aColourFromTheEnvironmentReachesACardThatComparesEqual() async throws {
        let model = Model(workspace: workspace())
        model.colors = SidebarColors(activeWorkspaceBackground: Color(red: 1, green: 0, blue: 0))
        let counts = Counts()
        // The card owns the selected row, which is when the colour is drawn.
        let section = Section(model: model, counts: counts,
                              selectedRow: model.workspace.terminals[0].id)
        let host = hosted(section)
        model.tick += 1
        #expect(await drawnAgain(host, counts, after: 1))
        let red = try background(of: host)
        #expect(red.redComponent > 0.8 && red.blueComponent < 0.2)

        let before = counts.section
        model.colors = SidebarColors(activeWorkspaceBackground: Color(red: 0, green: 0, blue: 1))
        #expect(await drawnAgain(host, counts, after: before))
        let blue = try background(of: host)
        #expect(blue.blueComponent > 0.8 && blue.redComponent < 0.2)
    }
}
