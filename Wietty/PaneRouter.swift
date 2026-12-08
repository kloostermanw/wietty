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
    /// How many times a log was put in the pane, the one already there included.
    private(set) var logOpens = 0

    /// Puts something in front of the local terminal.
    func show(_ override: PaneOverride) {
        self.override = override
        if case .log = override { logOpens += 1 }
    }

    /// Uncovers the local terminal, whatever was over it.
    func clear() {
        override = nil
    }

    /// The gear's action, and it toggles rather than shows.
    ///
    /// Load bearing, not a convenience. The panel has no close button. A tap on a
    /// row of this Mac takes it away (`localTerminalActivated`), but with no row at
    /// all, on a fresh install or after the last one is closed, there is nothing to
    /// tap, and while the sidebar is busy nothing can be. A gear that only assigned
    /// `.settings` left those states with no way out.
    func toggleSettings() {
        override = (override == .settings) ? nil : .settings
    }

    /// A row of this Mac was put in the pane, and takes the pane back
    /// (`TerminalSelection.onSelected`): a tap on a row, the answer of an open or an
    /// activation, or a request from MCP.
    ///
    /// Also for the row that was selected already, which changes no selection. That
    /// is exactly the row a user reaches for to leave whatever is covering it.
    ///
    /// Not called when the selection only follows: the selected row got another
    /// session, or left and a neighbour took its place, or the last row was closed
    /// and nothing is selected. None of those is somebody asking for a terminal, and
    /// taking Settings or a log away under whoever reads it would be a bug.
    func localTerminalActivated() {
        override = nil
    }

    /// Puts a terminal row in the pane, wherever the row lives. The one way in for a
    /// row, so that a row of this Mac is never held as an override.
    ///
    /// A row of another Mac covers the local terminal (`PaneOverride.remote`). A row
    /// of this Mac is what is covered: it becomes the local selection, and takes
    /// away what covers it. One the local section's state lacks is not selected
    /// (`TerminalSelection.select`), and nothing changes.
    func show(_ row: RowAddress, local: TerminalSelection) {
        switch row.source {
        case .local:
            local.select(row: row.terminal)
        case .connection:
            override = .remote(row)
        }
    }

    /// A connection removed while one of its rows, or one of its logs, was on screen
    /// takes it along and puts the local terminal back, because the rows went with the connection
    /// and a placeholder would be a dead end with nothing left to click out of it.
    ///
    /// Deliberately only the remote case. The settings panel is where connections are
    /// deleted now, so clearing any override here would make the panel vanish under
    /// the cursor of the person using it.
    func connectionsChanged(to ids: [UUID]) {
        switch override {
        case let .remote(row):
            if let connection = row.connection, !ids.contains(connection) { override = nil }
        case let .log(log):
            // A log of another Mac goes with its connection too: no store would ever
            // serve its feed again.
            if case let .connection(connection) = log.section, !ids.contains(connection) { override = nil }
        case let .workspaceSettings(page):
            // So does a workspace's page: its workspace was on that Mac.
            if case let .connection(connection) = page.section, !ids.contains(connection) { override = nil }
        default:
            break
        }
    }

    /// The row of another Mac the pane shows has left its section (closed, by
    /// anyone), and `SelectionAfterRemoval` has said what takes its place: another
    /// row of the same section, or nothing, which uncovers the local terminal.
    ///
    /// Only for an override, so only for a row of another Mac. A row of this Mac is
    /// the local selection, and `TerminalSelection` replaces one that left by the
    /// same rule.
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
    /// stays: its feed tells that the job is gone, and the pane says so ("Process not
    /// found") rather than closing under the reader. And the app's own settings panel belongs to no workspace at
    /// all, so removing one must not close it under the cursor of whoever is using it.
    ///
    /// - Parameter ids: the workspaces every section lists now. A page whose section
    ///   is listed without its workspace leaves the pane. A section that is not listed
    ///   says nothing: a connection that went takes its page through
    ///   `connectionsChanged`, and a store that is not connected has no list to judge
    ///   by.
    func workspacesChanged(to ids: [SectionSource: [UUID]]) {
        guard case let .workspaceSettings(page) = override,
              let listed = ids[page.section], !listed.contains(page.workspace) else { return }
        override = nil
    }
}
