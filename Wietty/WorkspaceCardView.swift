import SwiftUI
import WiettyCore
import WiettyShared

struct WorkspaceCardView: View {
    /// The workspace, its rows and its git state, as the control channel's models.
    /// The card draws from these whatever section it is in.
    let workspace: Workspace
    let collapsed: Bool
    /// What the card's section can do. A menu item is offered when its action exists
    /// (`WorkspaceMenu`, `TerminalRowMenu`), so this is also what makes a card of
    /// another Mac offer less than a local one.
    let actions: SectionActions
    /// What a local card shows that the models do not carry: processes, tests, checks,
    /// freshness, the config flags, a row's program status and its local only marker.
    /// Nil for a card of another Mac, which shows none of it.
    var extras: LocalWorkspaceExtras?
    /// Whether a row is the terminal the pane is showing, so the sidebar says which
    /// one is on screen. Defaulted so a caller that never marks a row can leave it
    /// out.
    var isSelected: (TerminalRow) -> Bool = { _ in false }
    /// The same question for a process row, by name. Defaulted for the same reason:
    /// a remote card's processes are not this app's to show.
    var isProcessSelected: (String) -> Bool = { _ in false }
    /// A tap on the header. Not one of `actions`, because every section has it and
    /// each keeps the answer somewhere else: the local section in its store, a
    /// remote one as a preference of this Mac.
    let onToggleCollapsed: () -> Void

    @Environment(\.sidebarColors) private var sidebarColors

    /// Whether the freshness detail popover is open, anchored on the `!` marker.
    @State private var showingFreshness = false

    /// The card is active when it owns the terminal the pane is showing, which is what
    /// the active-workspace colours highlight. Derived from the same `isSelected` the
    /// rows use, so the card and its rows cannot disagree about which is on screen.
    private var isActive: Bool { workspace.terminals.contains(where: isSelected) }

    /// The workspace's git state. Nil until the serving side knows it.
    private var git: GitState? { workspace.git }

    // What only a local card has. Each is read here, in the card's body, so a change
    // to one redraws this card.

    /// The workspace's tests. Empty on a remote card and on a workspace with none.
    private var tests: [ManagedProcess] { extras?.tests(for: workspace.id) ?? [] }
    /// The workspace's managed processes. Empty on a remote card.
    private var processes: [ManagedProcess] { extras?.processes(for: workspace.id) ?? [] }
    /// The workspace's configured checks, in menu order. Empty on any workspace with
    /// no `checks`, which draws the disabled empty-state row.
    private var checks: [ManagedProcess] { extras?.checks(for: workspace.id) ?? [] }
    /// This workspace's last freshness-check results. The red `!` marker appears
    /// when any is asking for action. Empty on a remote card, which shows no marker.
    private var freshness: [FreshnessResult] { extras?.freshness(for: workspace.id) ?? [] }
    private var configChanged: Bool { extras?.configChanged(workspace.id) ?? false }
    /// True without extras: a workspace of another Mac has no sync to turn on here.
    private var syncEnabled: Bool { extras?.isSyncEnabled(workspace.id) ?? true }
    /// The agents the two "Add Agent" submenus offer, in menu order. Empty on a
    /// remote card, which offers neither: those are this Mac's agents.
    private var agents: [AgentDefinition] { extras?.agents ?? [] }

    /// Starts one of the six actions the control channel has a method for.
    ///
    /// TEMPORARY in what it leaves out: nothing waits for the answer and a thrown
    /// error is dropped. Until task 10 the six are wrappers around what the card
    /// called before, which report a failure themselves (`ProjectStore.lastError`,
    /// the remote store's `lastActionError`) and keep the sidebar busy themselves.
    /// Task 10 makes the control busy until the answer and shows the error.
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
                if !collapsed {
                    aheadBehind
                }
            }
            if !collapsed {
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
                        onRun: { actions.runTest?($0, workspace) },
                        onRunAll: { actions.runAllTests?(workspace) },
                        onOpenLog: { actions.openTestLog?($0, workspace) },
                        onCopyId: { copyManagedProcessId($0, isTest: true) }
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
        .animation(.default, value: collapsed)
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
            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 12, alignment: .center)
            Text(workspace.name)
                .font(.title3)
                .lineLimit(1)
                .truncationMode(.middle)
            if configChanged {
                Button { actions.applyConfig?(workspace) } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(.orange)
                        .help("wietty.json changed on disk. Click to apply.")
                }
                .buttonStyle(.plain)
            }
            if freshness.needsAttention {
                Button { showingFreshness = true } label: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .help("A workspace check needs attention. Click for details.")
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingFreshness, arrowEdge: .bottom) {
                    FreshnessDetailView(results: freshness)
                }
            }
            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
        .onTapGesture { onToggleCollapsed() }
        .contextMenu {
            // Built from `WorkspaceMenu` rather than written out here, so which
            // items a card offers is asserted in CI rather than only by right
            // clicking one. This view supplies the actions, which is the half that
            // needs a card.
            ForEach(WorkspaceMenu.items(actions: actions, syncEnabled: syncEnabled)) { item in
                menuItem(item)
            }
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
            if let addAgent = actions.addAgent {
                agentSubmenu(item) { addAgent($0, workspace) }
            }
        case .addAgentWithArgs:
            if let addAgentWithArgs = actions.addAgentWithArgs {
                agentSubmenu(item) { addAgentWithArgs($0, workspace) }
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
            if let editWorkspace = actions.editWorkspace {
                Button(item.title) { editWorkspace(workspace) }
            }
        case .renameWorkspace:
            if let renameWorkspace = actions.renameWorkspace {
                Button(item.title) { renameWorkspace(workspace) }
            }
        case .enableConfigSync:
            if let enableConfigSync = actions.enableConfigSync {
                Button(item.title) { enableConfigSync(workspace) }
            }
        case .removeWorkspace:
            if let removeWorkspace = actions.removeWorkspace {
                Button(item.title) { removeWorkspace(workspace) }
            }
        }
    }

    /// One of the two agent submenus. Empty is a state worth drawing: a submenu with
    /// nothing in it reads as a menu that failed to build, so it says where agents
    /// come from instead.
    @ViewBuilder private func agentSubmenu(_ item: WorkspaceMenuItem,
                                           action: @escaping (AgentDefinition) -> Void)
        -> some View {
        Menu(item.title) {
            if agents.isEmpty {
                Button(WorkspaceMenu.noAgents) {}.disabled(true)
            } else {
                ForEach(agents) { agent in
                    Button(agent.displayName) { action(agent) }
                }
            }
        }
    }

    /// The `Checks` submenu: one entry per configured check, each a submenu offering
    /// "Run" and "Open log". Empty is drawn the same way an empty agent submenu is: a
    /// disabled row that says where checks come from, so it does not read as a menu
    /// that failed to build.
    @ViewBuilder private func checksSubmenu(_ item: WorkspaceMenuItem) -> some View {
        Menu(item.title) {
            if checks.isEmpty {
                Button(WorkspaceMenu.noChecks) {}.disabled(true)
            } else {
                ForEach(checks) { check in
                    Menu(check.name) {
                        Button("Run") { actions.runCheck?(check, workspace) }
                        Divider()
                        Button("Open log") { actions.openCheckLog?(check, workspace) }
                        Button("Clear log") { check.clearLog() }
                    }
                }
            }
        }
    }

    @ViewBuilder private func terminalRowMenuItem(_ item: TerminalRowMenuItem, row: TerminalRow) -> some View {
        switch item {
        case .rename:
            if let renameTerminal = actions.renameTerminal {
                Button(item.title) { renameTerminal(row, workspace) }
            }
        // Copies the row's session id, which is what the MCP tools resolve, so a
        // prompt can point another agent straight at this session.
        case .copyId: Button(item.title) { Clipboard.copy(row.session) }
        case .remove:
            if let removeTerminal = actions.removeTerminal {
                Button(item.title) { removeTerminal(row, workspace) }
            }
        case .close: Button(item.title) { perform { try await actions.close(row, workspace) } }
        }
    }

    /// The pasteboard handle for a process or test row: its `ManagedProcessID`, which
    /// the MCP `get_managed_process_*` tools resolve. A process and a test may share a
    /// name, so the handle carries which one this is.
    private func copyManagedProcessId(_ process: ManagedProcess, isTest: Bool) {
        Clipboard.copy(ManagedProcessID.string(projectId: workspace.id, name: process.name, isTest: isTest))
    }

    private var children: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !processes.isEmpty {
                ForEach(processes) { process in
                    ProcessRowView(
                        process: process,
                        isSelected: isProcessSelected(process.name),
                        onStart: { actions.startProcess?(process, workspace) },
                        onStop: { actions.stopProcess?(process, workspace) },
                        onRestart: { actions.restartProcess?(process, workspace) },
                        onKill: { actions.killProcess?(process, workspace) },
                        onOpenLog: { actions.openProcessLog?(process, workspace) },
                        onClearLog: { process.clearLog() },
                        onCopyId: { copyManagedProcessId(process, isTest: false) }
                    )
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
                    extras: extras,
                    isSelected: isSelected,
                    onActivate: { perform { _ = try await actions.activate(row, workspace) } },
                    onStop: { perform { try await actions.stop(row, workspace) } },
                    onRestart: { perform { _ = try await actions.restart(row, workspace) } },
                    onClose: { perform { try await actions.close(row, workspace) } }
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
    let extras: LocalWorkspaceExtras?
    let isSelected: (TerminalRow) -> Bool
    let onActivate: () -> Void
    let onStop: () -> Void
    let onRestart: () -> Void
    let onClose: () -> Void
    @ViewBuilder let menu: () -> Menu

    var body: some View {
        TerminalRowContent(
            row: row,
            extras: extras,
            isSelected: isSelected,
            onActivate: onActivate,
            onStop: onStop,
            onRestart: onRestart,
            onClose: onClose
        )
        .onTapGesture { onActivate() }
        .contextMenu { menu() }
    }
}

/// The leaf that renders one terminal row and reads the ticking state for it.
///
/// Reading here rather than in the card body is what confines a job/title/attention
/// re-render to this view. It hosts no menu, so its re-rendering dismisses nothing.
/// Issue #60.
///
/// A remote row is drawn from the model it was given: the section is redrawn with
/// every state the other Mac sends, and the row with it. A local row is given what
/// does not tick and asks `LocalWorkspaceExtras.currentRow` for the rest, which is
/// what keeps the local section from being redrawn by every title change.
private struct TerminalRowContent: View {
    let row: TerminalRow
    let extras: LocalWorkspaceExtras?
    let isSelected: (TerminalRow) -> Bool
    let onActivate: () -> Void
    let onStop: () -> Void
    let onRestart: () -> Void
    let onClose: () -> Void

    var body: some View {
        let row = extras?.currentRow(self.row) ?? self.row
        TerminalRowView(
            label: row.label,
            kind: row.kind,
            isExited: row.kind == RowKind.claude && row.exited,
            isRunning: row.running,
            needsAttention: row.needsAttention,
            programStatus: extras?.programStatus(row: row.id),
            isLocalOnly: extras?.isLocalOnly(row: row.id) ?? false,
            isSelected: isSelected(row),
            onPlay: onActivate,
            onStop: onStop,
            onRestart: onRestart,
            onClose: onClose
        )
    }
}
