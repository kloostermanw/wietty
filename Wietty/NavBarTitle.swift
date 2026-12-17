import Foundation
import WiettyCore
import WiettyShared

/// Where the thing in the pane comes from.
///
/// Two fields rather than one string, so the formatting rule lives in one place
/// and the lookup that finds the workspace does not have to know it.
struct PaneOrigin: Equatable {
    let workspace: String
    /// The Mac serving it, or nil for anything on this one.
    var connection: String?
}

/// What the bar above the pane says.
///
/// Two steps, both pure, because they can be wrong in different ways: finding the
/// workspace a selection belongs to, and turning that into a line of text. `line`
/// composes them, and the view is a `Text` around it.
@MainActor
enum NavBarTitle {
    /// The bar's whole line, for everything the pane can hold.
    ///
    /// Settings is answered here rather than by the two steps below because it
    /// belongs to no workspace: there is nothing for the lookup to find, and an
    /// empty bar over the panel would be a worse answer than naming it.
    ///
    /// - Parameter local: the local section's store's state, which names a row or a
    ///   log of this Mac. Empty while that store has no state, which leaves the bar
    ///   empty, as a row of another Mac whose connection has no state leaves it.
    static func line(for selection: PaneSelection,
                     local: [Workspace],
                     remote: (RowAddress) -> PaneOrigin?,
                     workspace: (WorkspaceAddress) -> PaneOrigin?) -> String? {
        if case .settings = selection { return "Settings" }
        // A workspace's own page is named for the workspace and for what it is, so
        // it does not read as one of that workspace's terminals. Nil when the
        // workspace is gone, which the lookup below already answers. The connection
        // comes first for another Mac's, as for a row (`text(for:)`).
        if case .workspaceSettings = selection {
            guard let origin = origin(for: selection, local: local, remote: remote,
                                      workspace: workspace) else { return nil }
            return text(for: PaneOrigin(workspace: "\(origin.workspace) settings",
                                        connection: origin.connection))
        }
        return text(for: origin(for: selection, local: local, remote: remote, workspace: workspace))
    }

    /// The workspace the pane's content belongs to, if it can still be named.
    ///
    /// Nil is a real answer at every branch and never a crash: a selection can
    /// outlive its row for a moment, a workspace can be removed while its log is
    /// on screen, and a connection may not have delivered a snapshot yet. An empty
    /// bar is right in all three cases, and a stale name would be worse than none.
    /// Settings answers nil too, for a different reason: it belongs to no workspace,
    /// which is why `line` names it instead of asking here.
    ///
    /// - Parameter local: the local section's store's state.
    /// - Parameter remote: the lookup for a row of another Mac, which lives in a
    ///   live state this has no business knowing about.
    /// - Parameter workspace: the lookup for a page's workspace, in the store of the
    ///   page's section.
    static func origin(for selection: PaneSelection,
                       local: [Workspace],
                       remote: (RowAddress) -> PaneOrigin?,
                       workspace: (WorkspaceAddress) -> PaneOrigin?) -> PaneOrigin? {
        switch selection {
        case .none, .settings:
            return nil
        case let .processLog(log):
            // Only this Mac's workspaces are known here, and a workspace id is unique
            // only on the Mac that owns it. A log of another Mac gets no line yet.
            guard log.section == .local else { return nil }
            return local.first { $0.id == log.job.workspace }
                .map { PaneOrigin(workspace: $0.name) }
        case let .workspaceSettings(page):
            return workspace(page)
        case let .row(row):
            // A row of this Mac is found by its id, so the bar keeps its line
            // through a restart, and while the row has no session.
            guard row.source == .local else { return remote(row) }
            return SelectedRow.find(row.terminal, in: local).map { PaneOrigin(workspace: $0.workspace.name) }
        }
    }

    /// The line itself. The connection comes first for anything on another Mac,
    /// because two Macs routinely have a workspace with the same name and the
    /// workspace alone would not say which one. That is also how the sidebar reads:
    /// the section header is the connection, the card under it is the workspace.
    static func text(for origin: PaneOrigin?) -> String? {
        guard let origin else { return nil }
        guard let connection = origin.connection else { return origin.workspace }
        return "\(connection) / \(origin.workspace)"
    }
}
