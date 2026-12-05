import Foundation
import WiettyCore
import WiettyShared

/// What the local section still reads straight from `ProjectStore`, by workspace id
/// and by row id.
///
/// The card draws a workspace from the package's models, and those carry what the
/// control channel carries: the local section gets them from its `WorkspaceStore`,
/// as every section does, its processes, tests and checks included (the `jobs`
/// part). What a local card shows beyond that, the config flags and a row's local
/// only marker, has not moved onto the channel yet and comes through here. A remote
/// section has no extras, and its cards show none of it.
///
/// Each member reads the store when it is called, so the view that calls it is the
/// view that is redrawn when the value changes: the card for the members by
/// workspace, the row's leaf for the members by row.
@MainActor
struct LocalWorkspaceExtras {
    let store: ProjectStore

    // MARK: By workspace

    /// Whether the workspace writes a `wietty.json`. True for a workspace that is no
    /// longer in the store, so that nothing offers to turn sync on for it.
    func isSyncEnabled(_ workspace: UUID) -> Bool {
        project(workspace).map { store.isSyncEnabled($0) } ?? true
    }

    /// Whether the workspace's `wietty.json` changed on disk and waits to be applied.
    func configChanged(_ workspace: UUID) -> Bool {
        store.configChangedOnDisk.contains(workspace)
    }

    // MARK: By row

    /// Whether the row is tracked locally and absent from `wietty.json`.
    func isLocalOnly(row: UUID) -> Bool {
        store.localOnlyTerminals.contains(row)
    }

    private func project(_ workspace: UUID) -> Project? {
        store.projects.first { $0.id == workspace }
    }
}
