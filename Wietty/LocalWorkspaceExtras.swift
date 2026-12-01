import Foundation
import WiettyCore
import WiettyShared

/// What the local section still reads straight from `ProjectStore`, by workspace id
/// and by row id.
///
/// The card draws a workspace from the package's models, and those carry what the
/// control channel carries. Everything else a local card shows has not moved onto
/// the channel yet and comes through here. A remote section has no extras, and its
/// cards show none of it.
///
/// Each member reads the store when it is called, so the view that calls it is the
/// view that is redrawn when the value changes: the card for the members by
/// workspace, the row's leaf for the members by row.
@MainActor
struct LocalWorkspaceExtras {
    let store: ProjectStore

    // MARK: By workspace

    /// The managed processes of a workspace, in the order their rows are drawn.
    func processes(for workspace: UUID) -> [ManagedProcess] {
        store.processes.processes(for: workspace)
    }

    /// The tests of a workspace, in the order their buttons are drawn.
    func tests(for workspace: UUID) -> [ManagedProcess] {
        store.testSupervisor.tests(for: workspace)
    }

    /// The configured checks of a workspace, in menu order.
    func checks(for workspace: UUID) -> [ManagedProcess] {
        store.checkSupervisor.checks(for: workspace)
    }

    /// The last freshness results of a workspace, which the red `!` marker is drawn from.
    func freshness(for workspace: UUID) -> [FreshnessResult] {
        store.freshness[workspace] ?? []
    }

    /// Whether the workspace writes a `wietty.json`. True for a workspace that is no
    /// longer in the store, so that nothing offers to turn sync on for it.
    func isSyncEnabled(_ workspace: UUID) -> Bool {
        project(workspace).map { store.isSyncEnabled($0) } ?? true
    }

    /// Whether the workspace's `wietty.json` changed on disk and waits to be applied.
    func configChanged(_ workspace: UUID) -> Bool {
        store.configChangedOnDisk.contains(workspace)
    }

    /// Whether the workspace's card is collapsed, which the serving store keeps for
    /// its own window.
    func isCollapsed(_ workspace: UUID) -> Bool {
        project(workspace)?.collapsed ?? false
    }

    /// The agents the two "Add Agent" submenus offer, in menu order.
    var agents: [AgentDefinition] { store.agents }

    // MARK: By row

    /// What the row's program says it is doing (`OSC 7501`), as the row draws it.
    func programStatus(row: UUID) -> ProgramStatusIndicator? {
        guard let ref = store.session(withRefId: row)?.ref else { return nil }
        return store.programStatusSummary(for: ref).flatMap(ProgramStatusIndicator.init)
    }

    /// Whether the row is tracked locally and absent from `wietty.json`.
    func isLocalOnly(row: UUID) -> Bool {
        store.localOnlyTerminals.contains(row)
    }

    // MARK: The models, mapped in process

    // The local section has no `WorkspaceStore` yet, so its models are made here from
    // the store's own values, in two halves, because of where each is read. A row's
    // label, its running and exited state and its bell change all the time
    // (`liveLabels`, `jobNames`, `attention`). Read where the section is built, each
    // such change draws the whole sidebar again and closes an open context menu,
    // which is what issue #60 fixed. So the section is given rows that carry what
    // does not tick, and each row's leaf view asks for the row as it is now.
    //
    // The pattern stays: a card is compared on what does not tick, and a row reads
    // its live values in its leaf through the card's `liveRow`. What goes in task 12
    // is how the two halves are made here. `workspace(for:)` goes, because the
    // section then draws the workspaces of a `WorkspaceStore` over the local control
    // socket, and `currentRow(_:)` is replaced by a lookup of the row in that store.

    /// A workspace as the section hands it to its card: its id, name and git state,
    /// and for each row what does not tick (id, session, kind, the stored name).
    ///
    /// The rows are built here by hand, and only the git state comes from the
    /// control channel's encoder. `running`, `exited` and `needsAttention` are false
    /// here whatever the row is doing: the leaf draws them from `currentRow(_:)`. A
    /// test pins that the two halves together are what the encoder serves.
    func workspace(for project: Project) -> Workspace {
        Workspace(id: project.id, name: project.name,
                  terminals: project.terminals.map { ref in
                      TerminalRow(id: ref.id, session: ref.sessionId, label: ref.displayName,
                                  kind: ref.kind.rawValue, running: false, exited: false,
                                  needsAttention: false)
                  },
                  git: store.gitInfo[project.id].map(ControlStateEncoder.git))
    }

    /// The row as the store has it now, with its live title, its run state and its
    /// bell: what the local section passes as the card's `liveRow`. Called in the
    /// row's leaf. A row that is gone is answered as it was given.
    ///
    /// The value is the one the control channel serves for the row
    /// (`ControlStateEncoder.row`).
    func currentRow(_ row: TerminalRow) -> TerminalRow {
        guard let ref = store.session(withRefId: row.id)?.ref else { return row }
        return ControlStateEncoder.row(ref, in: store)
    }

    private func project(_ workspace: UUID) -> Project? {
        store.projects.first { $0.id == workspace }
    }
}
