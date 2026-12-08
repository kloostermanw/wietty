import SwiftUI
import WiettyCore
import WiettyShared

/// A workspace's card in the sidebar.
///
/// **Compared, so an unchanged card is not drawn again.** A section's body runs
/// again whenever anything it reads changes, and a section on a `WorkspaceStore`
/// reads a list that is replaced on every title change. A card holds closures, which
/// cannot be compared, so on its own it would be drawn again each time, and drawing
/// a card again closes its open context menu (issue #60). The card is `Equatable` on
/// `compared`, and a section builds it with `.equatable()`: a card whose compared
/// content is the same keeps what it drew.
///
/// That puts a rule on every stored property. A change in one reaches the screen in
/// one of three ways, and each property says which:
/// - it is in `compared`;
/// - the body reads it from an `@Observable` object, so the body is run again by the
///   change itself, whatever `==` says;
/// - it is a closure that only acts when the user does, and draws nothing.
///
/// A plain value the body draws from and `compared` leaves out goes stale on screen.
struct WorkspaceCardView: View, Equatable {
    /// The workspace, its rows and its git state, as the control channel's models.
    /// The card draws from these whatever section it is in.
    ///
    /// Compared: the id, the name, the git state, and for each row its id, session
    /// and kind. A row's label, run state and bell are compared only when there is no
    /// `liveRow` to read them from.
    let workspace: Workspace
    /// Compared.
    let collapsed: Bool
    /// What the card's section can do. A menu item is offered when its action exists
    /// (`WorkspaceMenu`, `TerminalRowMenu`), so this is also what makes a card of
    /// another Mac offer less than a local one.
    ///
    /// Which of the optional actions exist is compared (`SectionActions.offered`).
    /// The actions themselves only act.
    let actions: SectionActions
    /// What the card draws of its workspace's entry of the section's `config` part:
    /// the markers after the name and whether the menu offers Enable config sync. Nil
    /// where the store has no `config` part (a Mac of 2.3.0) and for a workspace the
    /// part does not list, which is unknown and not "sync off": the card then draws no
    /// marker and offers no Enable config sync.
    ///
    /// Compared, and nothing else of the entry is (`CardConfig`).
    let config: CardConfig?
    /// Whether the card is this Mac's own, which is where Copy ID for agent is
    /// offered: a `ManagedProcessID` means something only to the serving Mac's MCP.
    ///
    /// Compared.
    let isLocal: Bool
    /// The workspace's processes, tests and checks: its entry of the section's `jobs`
    /// part, for this Mac and for another alike. Nil where the section's store has no
    /// `jobs` part (a Mac of 2.2.0), and for a workspace the part does not list. The
    /// card then draws no process rows, no tests and no `!` marker.
    ///
    /// With a `liveJob`, compared only for its shape (`JobWorkspace.shape`): which
    /// processes and tests there are, in order, and all that is drawn of the checks,
    /// which the card's own body draws (the `!` marker, the Checks submenu). A process
    /// or a test that changes state then draws only its own leaf. Without one, compared
    /// as drawn (`JobWorkspace.drawn`). Where a log ends is compared in neither.
    let jobs: JobWorkspace?
    /// A process's or a test's row as it is now, by kind, read in that row's leaf
    /// (`LiveJobLeaf`) and nowhere above it, as `liveRow` is for a terminal row: a
    /// change of state draws that leaf again and leaves the card, and its open menus,
    /// alone. Nil for a card whose jobs are complete as handed over.
    ///
    /// Whether there is one is compared. What it answers is tracked in the leaf.
    let liveJob: ((JobKind, JobRow) -> JobRow)?
    /// A row as it is now: its live title, whether it runs or has exited, its bell.
    /// Called in the row's leaf view and nowhere above it, so a change in what it
    /// answers draws that row again and nothing else. It has to read an `@Observable`
    /// for that, which is what tells the leaf of the change.
    ///
    /// Nil for a section whose rows are complete as they are handed over. Their
    /// ticking fields are then part of `compared`, and a change in one draws the card
    /// again.
    ///
    /// Whether there is one is compared. What it answers is tracked in the leaf.
    let liveRow: ((TerminalRow) -> TerminalRow)?
    /// The row the pane is showing, when it is one of this card's section, so the
    /// sidebar says which row is on screen. A row is marked when this is its id,
    /// whatever session it has: a selection names a row (`RowAddress`), and marks it
    /// through a restart and while it has no session.
    ///
    /// Compared, as the rows it marks.
    let selectedRow: UUID?
    /// The name of the process whose log the pane is showing, when it is a process of
    /// this workspace in this card's section.
    ///
    /// Compared.
    let selectedProcess: String?
    /// The object the section's actions act on (its store). A card is drawn with
    /// closures that act on it, so a card of a store that was replaced must not pass
    /// for the same card.
    ///
    /// Compared.
    let actingOn: ObjectIdentifier?
    /// The agents of the card's section, from its store's `agents`, in menu order. The
    /// two agent submenus list them, and Claude by name is offered when there are none.
    ///
    /// Compared.
    let agents: [Agent]
    /// What the menu offers of the workspace's management, from the section's store:
    /// whether it manages at all, Reset name, and the Group submenu's groups and mark.
    ///
    /// Compared.
    let management: WorkspaceCardActions
    /// A tap on the header. The section asks its store for the opposite of the
    /// collapse the state carries (`SectionActions.toggleWorkspaceCollapsed`), and
    /// the card is drawn again with the state that answers: it keeps no collapse of
    /// its own.
    ///
    /// Only acts.
    let onToggleCollapsed: () -> Void

    /// What `==` compares: everything the body draws from a plain value.
    struct Compared: Equatable, Sendable {
        /// What of a row does not tick.
        struct Row: Equatable, Sendable {
            let id: UUID
            let session: String
            let kind: String
        }

        let id: UUID
        let name: String
        let git: GitState?
        let collapsed: Bool
        let rows: [Row]
        /// The rows as they were handed over, when nothing else says what they show.
        let completeRows: [TerminalRow]?
        /// The rows that are marked, which is also whether the card is the active one.
        let selectedRows: [UUID]
        let selectedProcess: String?
        let jobs: JobWorkspace?
        let config: CardConfig?
        let isLocal: Bool
        let actingOn: ObjectIdentifier?
        let agents: [Agent]
        let management: WorkspaceCardActions
        let hasLiveRow: Bool
        let hasLiveJob: Bool
        let offered: [Bool]
    }

    /// The card's compared content, made once when the card is. `==` reads only
    /// this, so it asks nothing of the main actor and builds nothing.
    let compared: Compared

    init(workspace: Workspace, collapsed: Bool, actions: SectionActions,
         config: CardConfig? = nil,
         isLocal: Bool = false,
         jobs: JobWorkspace? = nil,
         liveJob: ((JobKind, JobRow) -> JobRow)? = nil,
         liveRow: ((TerminalRow) -> TerminalRow)? = nil,
         selectedRow: UUID? = nil,
         selectedProcess: String? = nil,
         actingOn: ObjectIdentifier? = nil,
         agents: [Agent] = [],
         management: WorkspaceCardActions = .unmanaged,
         onToggleCollapsed: @escaping () -> Void) {
        self.workspace = workspace
        self.collapsed = collapsed
        self.actions = actions
        self.config = config
        self.isLocal = isLocal
        self.jobs = jobs
        self.liveJob = liveJob
        self.liveRow = liveRow
        self.selectedRow = selectedRow
        self.selectedProcess = selectedProcess
        self.actingOn = actingOn
        self.agents = agents
        self.management = management
        self.onToggleCollapsed = onToggleCollapsed
        self.compared = Compared(
            id: workspace.id, name: workspace.name, git: workspace.git, collapsed: collapsed,
            rows: workspace.terminals.map { .init(id: $0.id, session: $0.session, kind: $0.kind) },
            completeRows: liveRow == nil ? workspace.terminals : nil,
            selectedRows: workspace.terminals
                .filter { Self.marks($0, selectedRow: selectedRow) }
                .map(\.id),
            selectedProcess: selectedProcess,
            jobs: liveJob == nil ? jobs?.drawn : jobs?.shape,
            config: config,
            isLocal: isLocal,
            actingOn: actingOn,
            agents: agents,
            management: management,
            hasLiveRow: liveRow != nil,
            hasLiveJob: liveJob != nil,
            offered: actions.offered)
    }

    nonisolated static func == (lhs: WorkspaceCardView, rhs: WorkspaceCardView) -> Bool {
        lhs.compared == rhs.compared
    }

    /// Whether a row is the terminal the pane is showing: the selected row, by its
    /// id.
    static func marks(_ row: TerminalRow, selectedRow: UUID?) -> Bool {
        row.id == selectedRow
    }

    private func isSelected(_ row: TerminalRow) -> Bool {
        Self.marks(row, selectedRow: selectedRow)
    }

    /// The row as it is now, for an action: the card is handed a local row without
    /// what ticks, and an action is given the row the user sees.
    private func live(_ row: TerminalRow) -> TerminalRow {
        liveRow?(row) ?? row
    }

    /// What a row's tap and its four buttons do.
    struct RowHandlers {
        let activate: () -> Void
        let stop: () -> Void
        let restart: () -> Void
        let close: () -> Void
    }

    /// The handlers of one row. Each asks for the row as it is at that moment, so an
    /// action receives its live title and run state whatever the card was drawn with.
    /// The workspace an action receives is the one the card was drawn with: it names
    /// the workspace and its rows, and is not where to read what a row is doing.
    func handlers(for row: TerminalRow) -> RowHandlers {
        RowHandlers(
            activate: { perform { _ = try await actions.activate(live(row), workspace) } },
            stop: { perform { try await actions.stop(live(row), workspace) } },
            restart: { perform { _ = try await actions.restart(live(row), workspace) } },
            close: { perform { try await actions.close(live(row), workspace) } })
    }

    @Environment(\.sidebarColors) private var sidebarColors

    /// Whether the freshness detail popover is open, anchored on the `!` marker.
    @State private var showingFreshness = false

    /// Whether the card can be collapsed: only where its store manages, since the
    /// collapse is the serving Mac's (D1). A card of a Mac of 2.1.0 is drawn expanded,
    /// with no chevron and a header that does not take a tap, rather than a chevron
    /// that does nothing.
    var isCollapsible: Bool { management.canManage }

    /// Whether the body is drawn collapsed: what the state says, where the card can be.
    var drawsCollapsed: Bool { collapsed && isCollapsible }

    /// The card is active when it owns the terminal the pane is showing, which is what
    /// the active-workspace colours highlight. Derived from the same selection the
    /// rows use, so the card and its rows cannot disagree about which is on screen.
    private var isActive: Bool { workspace.terminals.contains(where: isSelected) }

    /// The workspace's git state. Nil until the serving side knows it.
    private var git: GitState? { workspace.git }

    /// The workspace's tests, in the order their buttons are drawn. Empty without a
    /// `jobs` part and on a workspace with none.
    private var tests: [JobRow] { jobs?.tests ?? [] }
    /// The workspace's managed processes, in the order their rows are drawn.
    private var processes: [JobRow] { jobs?.processes ?? [] }
    /// The workspace's configured checks, in menu order. Empty on any workspace with
    /// no `checks`, which draws the disabled empty-state row.
    private var checks: [JobRow] { jobs?.checks ?? [] }
    /// The checks asking for action, which the red `!` marker is drawn for. Drawn as
    /// the rows carry them, never derived from a check's state.
    private var checksNeedingAction: [JobRow] { jobs?.checksNeedingAction ?? [] }
    /// The object the card's actions act on, which a job's leaf compares: a leaf that
    /// compares equal keeps the closures it has, so a leaf of a replaced store must
    /// not pass for the same leaf.
    private var owner: ObjectIdentifier? { compared.actingOn }

    /// Whether the card offers Copy ID for agent: on this Mac's section only.
    private var copiesId: Bool { isLocal }

    /// Names one of the workspace's jobs for a request.
    private func ref(_ kind: JobKind, _ row: JobRow) -> JobRef {
        JobRef(workspace: workspace.id, kind: kind, name: row.name)
    }

    /// Starts one of the requests the control channel has a method for.
    ///
    /// The card does not wait and drops what is thrown, because the action has seen
    /// to both by then: it keeps its section busy until the answer, and it has put a
    /// failure in the window's alert before it throws. See `SectionActions.requests`, which
    /// every section's requests are made by, on its `WorkspaceStore`.
    ///
    /// The task is not the card's: it is not cancelled when the card goes, so an
    /// action started here ends, and clears its section's busy state, whatever has
    /// happened to the view since.
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { try? await action() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The ahead/behind rows sit on their own line under the header rather
            // than beside the name, so a narrow sidebar truncates neither, and hug
            // it (2pt, not the 6pt between the other lines) to read as part of it.
            VStack(alignment: .leading, spacing: 2) {
                header
                if !drawsCollapsed {
                    aheadBehind
                }
            }
            if !drawsCollapsed {
                if let git {
                    IssuePRLineView(
                        branch: git.branch,
                        issueNumber: git.issueNumber,
                        issueURL: git.issueURL,
                        prNumber: git.prNumber,
                        prURL: git.prURL
                    )
                    .padding(.leading, 18)
                }
                if let checks = git?.checks {
                    ChecksLineView(checks: checks)
                        .padding(.leading, 18)
                }
                if !tests.isEmpty {
                    TestProcessesLineView(
                        tests: tests,
                        live: liveJob.map { read in { read(.test, $0) } },
                        owner: owner,
                        onRun: { actions.jobs?.start(ref(.test, $0)) },
                        onRunAll: { actions.jobs?.runAllTests(workspace.id) },
                        onCancel: { actions.jobs?.kill(ref(.test, $0)) },
                        onOpenLog: { actions.jobs?.openLog(ref(.test, $0)) },
                        onClearLog: { actions.jobs?.clearLog(ref(.test, $0)) },
                        onCopyId: copiesId ? { copyManagedProcessId($0, isTest: true) } : nil
                    )
                    .padding(.leading, 18)
                }
                // No leading inset: each row carries its status glyph in a fixed 12pt
                // slot that mirrors the header chevron, so the glyph sits in the same
                // left gutter as `▾` and the row label lines up with the project name
                // and the pills/checks/test lines above (all at leading 18).
                children
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .foregroundStyle(activeForeground)
        .background(activeBackground)
        .contentShape(Rectangle())
        .animation(.default, value: drawsCollapsed)
    }

    /// The active-workspace background, drawn only when this card owns the selected
    /// terminal and the user set a colour. `Color.clear` otherwise, so an untouched
    /// install draws no card background and nothing changes.
    @ViewBuilder private var activeBackground: some View {
        if let fill = WorkspaceHighlight.resolve(isActive: isActive)
            .background(active: sidebarColors.activeWorkspaceBackground) {
            fill
        } else {
            Color.clear
        }
    }

    /// The active-workspace foreground, applied the same way. `primary` when it does
    /// not apply, which is the default a card's text already draws in.
    private var activeForeground: AnyShapeStyle {
        if isActive, let foreground = sidebarColors.activeWorkspaceForeground {
            return AnyShapeStyle(foreground)
        }
        return AnyShapeStyle(.primary)
    }

    /// The git ahead/behind rows, right aligned under the header: one against the
    /// base branch, one against the upstream. The uncommitted count sits at the
    /// leading edge of the last row, aligned with the project name, or on a line
    /// of its own when the repo has no remote comparison. Draws nothing when there
    /// is neither a row nor a count.
    @ViewBuilder private var aheadBehind: some View {
        if let git {
            let rows = Self.aheadBehindRows(git)
            let count = UncommittedCountView(count: git.uncommitted)
            if !rows.isEmpty || count.isVisible {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(rows.indices, id: \.self) { index in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if index == rows.count - 1 && count.isVisible {
                                count.padding(.leading, Self.nameIndent)
                            }
                            Spacer(minLength: 0)
                            AheadBehindView(label: rows[index].label,
                                            behind: rows[index].behind,
                                            ahead: rows[index].ahead)
                        }
                    }
                    if rows.isEmpty {
                        count.padding(.leading, Self.nameIndent)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The header's chevron slot (12pt) plus its spacing (6pt): where the project
    /// name starts, so the uncommitted count lines up under it.
    private static let nameIndent: CGFloat = 18

    private static func aheadBehindRows(_ info: GitState) -> [(label: String, behind: Int, ahead: Int)] {
        var rows: [(label: String, behind: Int, ahead: Int)] = []
        if info.hasBase {
            rows.append((info.baseRef ?? "base", info.baseBehind, info.baseAhead))
        }
        if info.hasUpstream {
            rows.append((info.upstreamRef ?? "origin/\(info.branch)", info.behind, info.ahead))
        }
        return rows
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // No chevron on a card that cannot collapse: the slot stays, so the
            // name keeps its place.
            Image(systemName: drawsCollapsed ? "chevron.right" : "chevron.down")
                .font(.caption)
                .foregroundStyle(.secondary)
                .opacity(isCollapsible ? 1 : 0)
                .frame(width: 12, alignment: .center)
            Text(workspace.name)
                .font(.title3)
                .lineLimit(1)
                .truncationMode(.middle)
            ForEach(Self.markers(config), id: \.self) { marker in
                markerView(marker)
            }
            if !checksNeedingAction.isEmpty {
                Button { showingFreshness = true } label: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .help("A workspace check needs attention. Click for details.")
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingFreshness, arrowEdge: .bottom) {
                    FreshnessDetailView(checks: checksNeedingAction)
                }
            }
            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
        .onTapGesture { if isCollapsible { onToggleCollapsed() } }
        .contextMenu {
            // Built from `WorkspaceMenu` rather than written out here, so which
            // items a card offers is asserted in CI rather than only by right
            // clicking one. This view supplies the actions, which is the half that
            // needs a card.
            ForEach(WorkspaceMenu.items(actions: actions, agents: agents, config: config,
                                        card: management)) { item in
                menuItem(item)
            }
        }
    }

    /// One of the header's markers from the workspace's `config`. The first two are
    /// buttons, which the section's config actions answer; the third is a note.
    @ViewBuilder private func markerView(_ marker: CardMarker) -> some View {
        switch marker {
        case .changed:
            Button { actions.config?.apply(workspace.id) } label: {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .foregroundStyle(.orange)
                    .help("wietty.json changed on disk. Click to apply.")
            }
            .buttonStyle(.plain)
        case .approval:
            Button { actions.config?.askApproval(workspace.id) } label: {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(.orange)
                    .help("wietty.json has lines that wait for approval. Click to read them.")
            }
            .buttonStyle(.plain)
        case let .error(message):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .help(message)
        }
    }

    /// One item of the header's menu. `WorkspaceMenu` lists an item only when the
    /// section has its action, so each `if let` here is for the closure, not for the
    /// item.
    @ViewBuilder private func menuItem(_ item: WorkspaceMenuItem) -> some View {
        switch item {
        case .addTerminal:
            Button(item.title) { perform { _ = try await actions.openTerminal(workspace) } }
        case .addAgent:
            agentSubmenu(item) { agent in
                perform { _ = try await actions.openAgent(agent, nil, workspace) }
            }
        case .addAgentWithArgs:
            if let askAgentArguments = actions.askAgentArguments {
                agentSubmenu(item) { askAgentArguments($0, workspace) }
            }
        case .checks:
            checksSubmenu(item)
        case .addClaude:
            Button(item.title) { perform { _ = try await actions.openClaude(workspace) } }
        case .addWorkspace:
            if let addWorkspace = actions.addWorkspace {
                Button(item.title, action: addWorkspace)
            }
        case .separator:
            Divider()
        case .editWorkspace:
            if let edit = actions.config?.edit {
                Button(item.title) { edit(workspace.id) }
            }
        case .renameWorkspace:
            if let renameWorkspace = actions.renameWorkspace {
                Button(item.title) { renameWorkspace(workspace) }
            }
        case .resetWorkspaceName:
            if let resetWorkspaceName = actions.resetWorkspaceName {
                Button(item.title) { resetWorkspaceName(workspace) }
            }
        case .workspaceGroup:
            if let setWorkspaceGroup = actions.setWorkspaceGroup {
                groupSubmenu(item, setGroup: setWorkspaceGroup)
            }
        case .enableConfigSync:
            if let config = actions.config {
                Button(item.title) { config.enableSync(workspace.id) }
            }
        case .removeWorkspace:
            if let removeWorkspace = actions.removeWorkspace {
                Button(item.title) { removeWorkspace(workspace) }
            }
        }
    }

    /// One of the two agent submenus, offered only for a non empty list
    /// (`WorkspaceMenu.items`).
    @ViewBuilder private func agentSubmenu(_ item: WorkspaceMenuItem,
                                           action: @escaping (Agent) -> Void)
        -> some View {
        Menu(item.title) {
            ForEach(agents) { agent in
                Button(agent.name.trimmingCharacters(in: .whitespacesAndNewlines)) { action(agent) }
            }
        }
    }

    /// The Group submenu: the section's groups in the server's order, then None, each
    /// marked when it is the workspace's, and New group…, which asks a name.
    @ViewBuilder private func groupSubmenu(_ item: WorkspaceMenuItem,
                                           setGroup: @escaping (Workspace, UUID?) -> Void) -> some View {
        Menu(item.title) {
            ForEach(management.groups) { group in
                Button { setGroup(workspace, group.id) } label: {
                    markedLabel(group.name, marked: management.currentGroup == group.id)
                }
            }
            Button { setGroup(workspace, nil) } label: {
                markedLabel("None", marked: management.currentGroup == nil)
            }
            if let askNewGroup = actions.askNewGroup {
                Divider()
                Button("New group…") { askNewGroup(workspace) }
            }
        }
    }

    /// A menu entry, with a checkmark when it is the one in force.
    @ViewBuilder private func markedLabel(_ title: String, marked: Bool) -> some View {
        if marked {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    /// The `Checks` submenu: one entry per configured check, each a submenu offering
    /// "Run" (a run now, past the cache), "Stop" (enabled only while the check runs,
    /// so a check waiting on input can be ended), "Open log" and "Clear log", each a
    /// request on the section's store (`JobActions`). Empty is drawn the same way an empty agent submenu is: a
    /// disabled row that says where checks come from, so it does not read as a menu
    /// that failed to build.
    @ViewBuilder private func checksSubmenu(_ item: WorkspaceMenuItem) -> some View {
        Menu(item.title) {
            if checks.isEmpty {
                Button(WorkspaceMenu.noChecks) {}.disabled(true)
            } else {
                ForEach(checks) { check in
                    Menu(check.name) {
                        Button("Run") { check.whenStartable { actions.jobs?.start(ref(.check, check)) } }
                        Button("Stop") { actions.jobs?.stop(ref(.check, check)) }
                            .disabled(!check.isRunning)
                        Divider()
                        Button("Open log") { actions.jobs?.openLog(ref(.check, check)) }
                        Button("Clear log") { actions.jobs?.clearLog(ref(.check, check)) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func terminalRowMenuItem(_ item: TerminalRowMenuItem, row: TerminalRow) -> some View {
        switch item {
        case .rename:
            if let askRename = actions.askRename {
                Button(item.title) { askRename(live(row), workspace) }
            }
        // Copies the row's session id, which is what the MCP tools resolve, so a
        // prompt can point another agent straight at this session.
        case .copyId: Button(item.title) { Clipboard.copy(row.session) }
        case .close: Button(item.title, action: handlers(for: row).close)
        }
    }

    /// The pasteboard handle for a process or test row: its `ManagedProcessID`, which
    /// the MCP `get_managed_process_*` tools resolve. A process and a test may share a
    /// name, so the handle carries which one this is.
    private func copyManagedProcessId(_ row: JobRow, isTest: Bool) {
        Clipboard.copy(ManagedProcessID.string(projectId: workspace.id, name: row.name, isTest: isTest))
    }

    private var children: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !processes.isEmpty {
                ForEach(processes) { process in
                    let job = ref(.process, process)
                    // The row's state is read in the leaf, not here, so its change
                    // leaves the card's body (and its open menus) alone.
                    LiveJobLeaf(content: ProcessRowView(
                        row: process,
                        owner: owner,
                        isSelected: process.name == selectedProcess,
                        onStart: { actions.jobs?.start(job) },
                        onStop: { actions.jobs?.stop(job) },
                        onRestart: { actions.jobs?.restart(job) },
                        onKill: { actions.jobs?.kill(job) },
                        onOpenLog: { actions.jobs?.openLog(job) },
                        onClearLog: { actions.jobs?.clearLog(job) },
                        onCopyId: copiesId ? { copyManagedProcessId(process, isTest: false) } : nil
                    ), live: liveJob.map { read in { read(.process, $0) } })
                }
            }
            ForEach(workspace.terminals) { row in
                // What a row shows is read in its leaf, not here: reading it in this
                // card body is what let a job/title/attention change re-render the
                // card and tear down an open menu. `TerminalRowLayout` hosts the row's
                // tap and context menu without reading any of it; `TerminalRowContent`,
                // one level down, does the reading. Issue #60.
                TerminalRowLayout(
                    row: row,
                    liveRow: liveRow,
                    isSelected: isSelected(row),
                    handlers: handlers(for: row)
                ) {
                    // Built from `TerminalRowMenu` rather than written out here, so
                    // which items a row offers is asserted in CI (`TerminalRowMenuTests`)
                    // rather than only by right clicking one, the same as the header menu.
                    ForEach(TerminalRowMenu.items(kind: row.kind, actions: actions)) { item in
                        terminalRowMenuItem(item, row: row)
                    }
                }
            }
        }
    }
}

/// The stable host for one terminal row's tap target and context menu.
///
/// It reads none of the ticking store state, so a job, title, or attention change
/// does not re-run this body and cannot dismiss an open row menu. The reading is done
/// one level down in `TerminalRowContent`, whose internal re-render leaves this view's
/// `.contextMenu` attachment untouched. This is the row-level half of the fix that
/// keeps the workspace-card menus from dismissing themselves. Issue #60.
///
/// Named for what it is and not `TerminalRow`, which is the package's model of a row.
///
/// This view and `TerminalRowContent` carry the same per-row inputs, forwarded field
/// for field: what a row shows must be read in the leaf, not here, so adding or removing
/// a row input means editing the `children` call site, this struct, and `TerminalRowContent`
/// in lockstep. The compiler checks arity but not that each field is wired to its match.
private struct TerminalRowLayout<Menu: View>: View {
    let row: TerminalRow
    let liveRow: ((TerminalRow) -> TerminalRow)?
    let isSelected: Bool
    let handlers: WorkspaceCardView.RowHandlers
    @ViewBuilder let menu: () -> Menu

    var body: some View {
        TerminalRowContent(
            row: row,
            liveRow: liveRow,
            isSelected: isSelected,
            handlers: handlers
        )
        .onTapGesture { handlers.activate() }
        .contextMenu { menu() }
    }
}

/// The leaf that renders one terminal row and reads the ticking state for it.
///
/// Reading here rather than in the card body is what confines a job/title/attention
/// re-render to this view. It hosts no menu, so its re-rendering dismisses nothing.
/// Issue #60.
///
/// With a `liveRow` the row it was given says which row it is, and `liveRow` says
/// what the row shows. Without one the row it was given is complete, and is drawn as
/// it is. Not private, so a test can ask what a leaf draws.
struct TerminalRowContent: View {
    let row: TerminalRow
    let liveRow: ((TerminalRow) -> TerminalRow)?
    let isSelected: Bool
    let handlers: WorkspaceCardView.RowHandlers

    var body: some View { view }

    /// The row as drawn. Everything that ticks is read here: the live row, its
    /// status and its local only marker included.
    var view: TerminalRowView {
        let row = liveRow?(self.row) ?? self.row
        return TerminalRowView(
            label: row.label,
            kind: row.kind,
            isExited: row.kind == RowKind.claude && row.exited,
            isRunning: row.running,
            needsAttention: row.needsAttention,
            programStatus: row.status.flatMap(ProgramStatusIndicator.init),
            isLocalOnly: row.localOnly,
            isSelected: isSelected,
            onPlay: handlers.activate,
            onStop: handlers.stop,
            onRestart: handlers.restart,
            onClose: handlers.close
        )
    }
}
