import Foundation
import WiettyCore
import WiettyShared

/// Connects the pane's selection to everything it reads and everything that has to
/// hear about it.
///
/// Three connections, and they used to be made inside `ContentView`'s `.task`. That
/// was wrong: wiring made inside a view's task is the one part of this path no test
/// could drive, so the lines that join the halves together were the lines nothing
/// checked.
///
/// What moves the selection is not wired here. A tap, an answer, a tapped banner and
/// MCP's `show_terminal` (read from the local store's events by `ControlEventRouter`)
/// all go through `PaneRouter.show(_:local:)`.
///
/// Called while the app builds its object graph, before any scene exists.
@MainActor
enum TerminalSelectionWiring {
    /// - Parameter selection: what the pane reads.
    /// - Parameter terminals: the service told which session is on screen.
    /// - Parameter router: told when a row of this Mac is put in the pane, so
    ///   whatever was covering the terminal is taken away.
    /// - Parameter local: this Mac's own section. The selection names one of its
    ///   rows and reads that row's session from it.
    static func connect(selection: TerminalSelection,
                        terminals: TerminalStack,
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
    }
}
