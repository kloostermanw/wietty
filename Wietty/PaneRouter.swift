import Foundation
import Observation

/// What is covering the local terminal in the main window's pane, and every rule
/// that uncovers it.
///
/// A type of its own, and owned by the app rather than by `ContentView`, for one
/// reason: ⌘, and the app menu item are declared in the scene's `commands`, which
/// cannot reach a view's `@State`. Both ways in then set one property, and the pane
/// draws whatever it says.
///
/// The rules live here rather than in the view's closures because they are what can
/// be wrong, and a rule inside a `.task` closure cannot be asserted in CI. What the
/// pane then shows is `PaneSelection.resolve`'s job, not this one's.
@MainActor
@Observable
final class PaneRouter {
    /// `private(set)` so the answer to "what can change what the pane shows" is the
    /// list of methods below rather than every file holding a reference.
    private(set) var override: PaneOverride?

    /// Puts something in front of the local terminal.
    func show(_ override: PaneOverride) {
        self.override = override
    }

    /// Uncovers the local terminal, whatever was over it.
    func clear() {
        override = nil
    }

    /// The gear's action, and it toggles rather than shows.
    ///
    /// Load bearing, not a convenience. The panel has no close button, and the row
    /// that would otherwise clear it is the row the pane was already showing, which
    /// `GhosttyService.select` refuses to re-select (`guard selected != session`), so
    /// its callback never fires. With no local terminal selected at all, on a fresh
    /// install or after the last one is closed, there is no row to click either. A
    /// gear that only assigned `.settings` left both states with no way out.
    func toggleSettings() {
        override = (override == .settings) ? nil : .settings
    }

    /// A local terminal the user activated takes the pane back.
    ///
    /// Called from the row's own action rather than only from the service's
    /// selection callback, because activating the terminal that is already selected
    /// changes no selection and so produces no callback. That is exactly the row a
    /// user reaches for to leave whatever is covering it.
    func localTerminalActivated() {
        override = nil
    }

    /// A local selection made anywhere else: a click on another row, the MCP server,
    /// a remote client. Only a real selection: the service also selects nil when the
    /// last local terminal is closed, and blanking a pane someone is reading would be
    /// a bug rather than an intent.
    func localSelectionChanged(to session: String?) {
        if session != nil { override = nil }
    }

    /// A connection removed while one of its rows was on screen takes the row with
    /// it and puts the local terminal back, because the rows went with the connection
    /// and a placeholder would be a dead end with nothing left to click out of it.
    ///
    /// Deliberately only the remote case. The settings panel is where connections are
    /// deleted now, so clearing any override here would make the panel vanish under
    /// the cursor of the person using it.
    func connectionsChanged(to ids: [UUID]) {
        if case let .remote(row) = override, let connection = row.connection,
           !ids.contains(connection) {
            override = nil
        }
    }

    /// The row the pane shows has left its section (closed, by anyone), and
    /// `SelectionAfterRemoval` has said what takes its place: another row of the same
    /// section, or nothing, which uncovers the local terminal.
    ///
    /// Only while that row is still what the pane shows. The user may have put
    /// something else there in the meantime, and that stays.
    ///
    /// A restart needs nothing here. The selection names the row, the row keeps its
    /// id, and the pane's view shows whichever session the row has.
    func rowGone(_ row: RowAddress, replacement: UUID?) {
        guard override == .remote(row) else { return }
        override = replacement.map { .remote(RowAddress(source: row.source, terminal: $0)) }
    }

    /// A workspace removed while its page was on screen takes the page with it, for
    /// the same reason a removed connection takes its session: the card and its rows
    /// went with the workspace, so the page would be a dead end with nothing left in
    /// the sidebar to click out of it.
    ///
    /// Only that page, deliberately. A process log belongs to a workspace too and
    /// stays: it is text this app already holds, so it is still readable after the
    /// workspace is gone. And the app's own settings panel belongs to no workspace at
    /// all, so removing one must not close it under the cursor of whoever is using it.
    func workspacesChanged(to ids: [UUID]) {
        if case let .workspaceSettings(project) = override, !ids.contains(project) {
            override = nil
        }
    }
}
