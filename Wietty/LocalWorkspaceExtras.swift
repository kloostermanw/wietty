import Foundation
import WiettyCore
import WiettyShared

/// What the local section still reads straight from `ProjectStore`, by workspace id
/// and by row id.
///
/// The card draws a workspace from the package's models, and those carry what the
/// control channel carries: the local section gets them from its `WorkspaceStore`,
/// as every section does. Everything else a local card shows has not moved onto the
/// channel yet and comes through here. A remote section has no extras, and its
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

    private func project(_ workspace: UUID) -> Project? {
        store.projects.first { $0.id == workspace }
    }
}
