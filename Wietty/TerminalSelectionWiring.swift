import Foundation
import WiettyCore
import WiettyShared

/// Connects the pane's selection to everything that moves it and everything that has
/// to hear about it.
///
/// Five connections, and they used to be made inside `ContentView`'s `.task`. That
/// was wrong twice over. A request raised before the first view appeared was simply
/// dropped, where the code this replaced recovered by reading the service's selection
/// once as the view started. And wiring made inside a view's task is the one part of
/// this path no test could drive, so the lines that join the halves together were
/// the lines nothing checked.
///
/// Called while the app builds its object graph instead, before any scene exists.
@MainActor
enum TerminalSelectionWiring {
    /// - Parameter selection: what the pane reads.
    /// - Parameter terminals: raises a request when a terminal is opened by a caller
    ///   that asks for it to be shown (MCP, and the window's own actions that have
    ///   no method on the channel yet), and when everything is torn down.
    /// - Parameter store: raises `StoreEvent.showTerminal` when a session is asked
    ///   for, by an agent's `select_process` or by the old remote routes.
    /// - Parameter router: told when a row of this Mac is put in the pane, so
    ///   whatever was covering the terminal is taken away.
    /// - Parameter local: this Mac's own section. The selection names one of its
    ///   rows and reads that row's session from it.
    static func connect(selection: TerminalSelection,
                        terminals: TerminalStack,
                        store: ProjectStore,
                        router: PaneRouter,
                        local: WorkspaceStore) {
        // The session of the selected row, for every state the local store gets.
        selection.follow { [weak local] in
            TerminalSelection.Rows(workspaces: local?.workspaces ?? [],
                                   connected: local?.state == .connected)
        }
        // So the service knows what is on screen. See
        // `GhosttyService.displayedSessionChanged`.
        selection.onChanged = { [weak service = terminals.ghostty.ghosttyService] previous, current in
            service?.displayedSessionChanged(from: previous, to: current)
        }
        // A row of this Mac put in the pane takes the pane back from whatever was
        // covering it, also when it is the row that was selected all along: that is
        // the row a user reaches for to leave Settings. A selection that only
        // follows its row, or takes the place of a row that left, does not arrive
        // here, so a restart or a close by another client leaves what covers the
        // terminal where it is.
        selection.onSelected = { router.localTerminalActivated() }
        // Both name a session. The selection finds the row that has it, and holds
        // the request while no row has (`TerminalSelection.show`).
        terminals.ghostty.displayRequests.handler = { session in selection.show(session: session) }
        store.events.subscribe { event in
            if case let .showTerminal(sessionId) = event { selection.show(session: sessionId) }
        }
    }
}
