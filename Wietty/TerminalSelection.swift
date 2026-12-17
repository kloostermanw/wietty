import Foundation
import Observation
import WiettyCore
import WiettyShared

/// Which row of this Mac the window's pane shows, and the session that row has.
///
/// **The selection is the row.** A row keeps its id for its whole life and gets
/// another session with every restart and every revival, by anyone. `row` names the
/// row, and `current` is derived from it: the session the row has in the local
/// store's state, read again for every state. So a restart of the selected row, from
/// this window, from another client or from MCP, is followed without anyone asking,
/// and the pane of this window is moved by nobody else's open or restart.
///
/// **When the row leaves** its section (closed, by anyone), the row that takes its
/// place is chosen here, by the rule every section has (`SelectedRowTrack`,
/// `SelectionAfterRemoval`). The core chooses nothing.
///
/// **One way in.** `select(row:)`, through `PaneRouter.show(_:local:)`: a tap, the
/// answer of an action, a tapped banner, or MCP's request to show a row, which the
/// core sends this window as `show_terminal` once the row is in the state
/// (`ControlEventRouter`).
///
/// `current` is the session on screen: what the pane is drawn for
/// (`TerminalPaneInputs`), so "the session on screen" means what it meant while the
/// selection was a session. The core is not told it: which terminal a window shows is
/// the window's own business.
///
/// Owned by `WiettyApp` rather than by `ContentView`, for the reason `PaneRouter` is:
/// the app menu can reach it and a view's `@State` cannot be reached from `commands`.
@MainActor
@Observable
final class TerminalSelection {
    /// The local section's state, as far as the selection needs it.
    struct Rows: Equatable {
        var workspaces: [Workspace] = []
        /// The local store is `.connected`, so `workspaces` is current.
        var connected = false
    }

    /// The selected row of this Mac, or nil for none. What marks a row in the local
    /// section, and what `PaneSelection.resolve` is handed.
    private(set) var row: UUID?
    /// The session the pane shows: the one the selected row has, or last had while
    /// the local store is not connected. Nil with no row selected, and for a row
    /// that has no session.
    private(set) var current: String?

    /// Told after every change of `current`, with both sides of it. Nothing of the app
    /// listens today (the core used to be told, and no longer is); the tests read the
    /// changes through it. A change of session is not a selection: a restart of the
    /// selected row arrives here and nowhere else.
    @ObservationIgnored var onChanged: ((_ previous: String?, _ current: String?) -> Void)?
    /// Told when a row of this Mac is put in the pane by `select(row:)`, also when
    /// that row was the selected one already. Wired by the app to `PaneRouter`,
    /// which takes away whatever covers the terminal. Not told when the selection only follows: a new session of the
    /// same row, or the row that takes the place of one that left. Those must not
    /// take Settings, a log or a row of another Mac off the screen.
    @ObservationIgnored var onSelected: (() -> Void)?

    @ObservationIgnored private var track = SelectedRowTrack()
    /// Where the local section's state is read from. Nil until `follow`.
    @ObservationIgnored private var rows: (@MainActor () -> Rows)?
    /// The last state taken in.
    @ObservationIgnored private var seen = Rows()
    /// Counts the readings, so that only the last one's observation reads again.
    @ObservationIgnored private var reading = 0

    // MARK: - The local section's state

    /// Follows the local section's state from here on: reads it now, and again a
    /// main actor turn after each change that is announced.
    ///
    /// By observation and not from a view. The pane's view is not drawn while
    /// something covers the terminal, and MCP has to be able to move the selection
    /// under Settings, as the selection has to leave a row that was closed there.
    ///
    /// - Parameter rows: reads the local store's `workspaces` and `state`, which are
    ///   `@Observable`.
    func follow(_ rows: @escaping @MainActor () -> Rows) {
        self.rows = rows
        read()
    }

    /// Reads the state now. Also what `select(row:)` does first, so it does not decide
    /// on a state older than the one the store holds: an answer or an event arrives
    /// after the state it follows, and the observation's own reading is a turn behind
    /// the store.
    func read() {
        guard let rows else { return }
        reading += 1
        let reading = reading
        let now = withObservationTracking {
            rows()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.reading == reading else { return }
                self.read()
            }
        }
        saw(now.workspaces, connected: now.connected)
    }

    /// Takes in one state of the local section. The selected row is looked up: its
    /// session is what the pane shows, and a row that left is replaced
    /// (`SelectedRowTrack`).
    func saw(_ workspaces: [Workspace], connected: Bool) {
        seen = Rows(workspaces: workspaces, connected: connected)
        step()
    }

    // MARK: - The way in

    /// Selects a row of this Mac: a tap, the answer of an open or an activation, a
    /// tapped banner, or MCP's `show_terminal`.
    ///
    /// Only a row the local section's state has. A row it lacks was closed, or is
    /// not there yet, and selecting it would leave the pane on a row that may never
    /// come: the selection then stays as it is, and false is answered.
    @discardableResult
    func select(row terminal: UUID) -> Bool {
        read()
        guard SelectedRow.find(terminal, in: seen.workspaces) != nil else { return false }
        choose(terminal)
        return true
    }

    // MARK: - Private

    private func choose(_ terminal: UUID) {
        if row != terminal {
            row = terminal
            track = SelectedRowTrack()
        }
        step()
        onSelected?()
    }

    /// What the last state means for the selected row.
    private func step() {
        guard let selected = row else { return }
        switch track.saw(seen.workspaces, connected: seen.connected, row: selected) {
        case .keep:
            break
        case let .select(next):
            row = next
            track = SelectedRowTrack()
            _ = track.saw(seen.workspaces, connected: seen.connected, row: next)
        case .clear:
            row = nil
            track = SelectedRowTrack()
        }
        setCurrent(track.session)
    }

    private func setCurrent(_ session: String?) {
        guard session != current else { return }
        let previous = current
        current = session
        onChanged?(previous, session)
    }
}
