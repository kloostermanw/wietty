import Foundation
import Observation
import WiettyCore
import WiettyShared

/// How a held request is given up after a time.
///
/// A value and not a call to `Task.sleep`, so a test holds the moment itself: it
/// keeps what is scheduled and fires it when it chooses, and nothing waits.
struct HoldTimer {
    /// Calls `fire` on the main actor once `delay` has passed, unless the closure
    /// this answers was called first.
    var schedule: @MainActor (_ delay: Duration, _ fire: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)

    /// The app's: a sleeping task, cancelled by the closure it answers.
    static let sleeping = HoldTimer { delay, fire in
        let task = Task { @MainActor in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            fire()
        }
        return { task.cancel() }
    }
}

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
/// **Two ways in.** `select(row:)` is the window's own: a tap, or the answer of an
/// action. `show(session:)` is a request from the core, made in process for the
/// callers that may move this pane: MCP's `select_process`, `spawn_process` and
/// `restart_process`, and the window's own actions that have no method on the
/// channel yet. It names a session, so the row that has it is looked up, and a
/// session no row has yet is held (see `show`).
///
/// `current` is what `GhosttyService.displayedSessionChanged` is told, so "the
/// session on screen" means what it meant while the selection was a session.
///
/// Owned by `WiettyApp` rather than by `ContentView`, for the reason `PaneRouter` is:
/// the app menu can reach it and a view's `@State` cannot be reached from `commands`.
@MainActor
@Observable
final class TerminalSelection {
    /// How long a request to show a session no row has yet is held.
    static let showHold: Duration = .seconds(2)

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

    /// Told after every change of `current`, with both sides of it. Wired by the app
    /// to the service (`GhosttyService.displayedSessionChanged`). A change of session
    /// is not a selection: a restart of the selected row arrives here and nowhere
    /// else.
    @ObservationIgnored var onChanged: ((_ previous: String?, _ current: String?) -> Void)?
    /// Told when a row of this Mac is put in the pane: by `select(row:)` or by a
    /// `show(session:)` that found its row, also when that row was the selected one
    /// already. Wired by the app to `PaneRouter`, which takes away whatever covers
    /// the terminal. Not told when the selection only follows: a new session of the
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
    /// The request held for a row that has not arrived, and what withdraws its time
    /// limit.
    @ObservationIgnored private var held: (session: String, token: Int, cancel: @MainActor () -> Void)?
    @ObservationIgnored private var lastToken = 0
    @ObservationIgnored private let hold: Duration
    @ObservationIgnored private let timer: HoldTimer

    /// - Parameter hold: how long a held request waits for its row.
    /// - Parameter timer: what ends that wait. A test passes one it fires itself.
    init(hold: Duration = TerminalSelection.showHold, timer: HoldTimer = .sleeping) {
        self.hold = hold
        self.timer = timer
    }

    /// The session a request to show is held for, or nil when none is held.
    var heldSession: String? { held?.session }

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

    /// Reads the state now. Also what `select(row:)` and `show(session:)` do first,
    /// so neither decides on a state older than the one the store holds: an answer
    /// arrives after the state its action produced, and the observation's own
    /// reading is a turn behind the store.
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

    /// Takes in one state of the local section.
    ///
    /// A held request whose row has arrived is honoured first, and is then a
    /// selection like any other. Otherwise the selected row is looked up: its
    /// session is what the pane shows, and a row that left is replaced
    /// (`SelectedRowTrack`).
    func saw(_ workspaces: [Workspace], connected: Bool) {
        seen = Rows(workspaces: workspaces, connected: connected)
        if let held, let found = LocalRows.find(session: held.session, in: workspaces) {
            choose(found.row.id)
            return
        }
        step()
    }

    // MARK: - The two ways in

    /// Selects a row of this Mac: a tap, or the answer of an open or an activation.
    ///
    /// Only a row the local section's state has. A row it lacks was closed, or is
    /// not there yet, and selecting it would leave the pane on a row that may never
    /// come: the selection then stays as it is, and false is answered.
    ///
    /// A selection the user makes ends a held request: it was made later, and the
    /// later one wins, as it did when both were honoured at once.
    @discardableResult
    func select(row terminal: UUID) -> Bool {
        read()
        guard SelectedRow.find(terminal, in: seen.workspaces) != nil else { return false }
        choose(terminal)
        return true
    }

    /// The core asks for a session to be shown, or with nil for the pane to be
    /// emptied (everything was torn down).
    ///
    /// The row that has the session is selected. When no row of the state has it,
    /// the state that carries it is on its way: the core raises the request as soon
    /// as its row has the session, and the state that says so reaches this window
    /// over the channel a turn or more after that. The request is then held until a
    /// state has the row, and dropped when `hold` has passed without one, or when a
    /// later request or a selection takes its place.
    func show(session: String?) {
        guard let session else {
            deselect()
            return
        }
        read()
        if let found = LocalRows.find(session: session, in: seen.workspaces) {
            choose(found.row.id)
            return
        }
        dropHeld()
        lastToken += 1
        let token = lastToken
        let cancel = timer.schedule(hold) { [weak self] in
            guard let self, self.held?.token == token else { return }
            self.held = nil
        }
        held = (session: session, token: token, cancel: cancel)
    }

    /// Selects nothing.
    func deselect() {
        dropHeld()
        row = nil
        track = SelectedRowTrack()
        setCurrent(nil)
    }

    // MARK: - Private

    private func choose(_ terminal: UUID) {
        dropHeld()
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

    private func dropHeld() {
        held?.cancel()
        held = nil
    }
}
