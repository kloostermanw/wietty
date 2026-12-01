import SwiftUI
import WiettyCore
import WiettyShared

/// The right half of the main window: whatever is selected, and nothing else.
///
/// Five things can be drawn here and they are not interchangeable. A local
/// terminal is a libghostty surface the app owns and keeps alive for the row's
/// whole life (`LocalTerminalView`). A remote one is a libghostty surface fed from
/// another Mac (`RemoteRowPane`, over `RemoteSurfacePane`) that exists only while it is
/// on screen. A
/// process log is text this app already holds (`ProcessLogView`). Settings is a
/// form (`SettingsView`), here rather than in a window of its own, and one
/// workspace's own page (`WorkspaceSettingsView`) is there beside it. This view is
/// the seam, and it holds nothing itself.
struct RightTerminalView: View {
    let store: ProjectStore
    let preferences: UIPreferences
    let terminals: TerminalStack
    /// For resolving a selected remote row to the connection that serves it.
    /// Observed rather than read once: removing a connection has to take its
    /// terminal off the screen.
    let remoteConnections: RemoteConnectionsStore
    /// Only for `SettingsView`, which edits the connection list and has to make the
    /// controller resync when it does.
    let remoteWorkspaces: WorkspaceStoresController
    /// Only for `SettingsView`, whose Notifications tab shows the permission state
    /// and posts the test notification. The app's one notifier, so what that tab
    /// reports is the state the bells themselves are subject to.
    let bells: BellNotifier
    /// Also only for `SettingsView`'s Notifications tab, and the app's one instance
    /// for the same reason `bells` is: the toggle has to drive the config the live
    /// surfaces are actually running on.
    let desktopNotifications: DesktopNotificationSetting
    /// Only for `SettingsView`'s General tab, and the app's one instance for the same
    /// reason `desktopNotifications` is: the colour wells write the file the live
    /// surfaces reload.
    let ghosttyColors: GhosttyColorSettings
    /// Only for `SettingsView`'s Prompt templates tab, and the app's one instance for
    /// the same reason the others are: the popup lists what that tab edits.
    let promptTemplates: PromptTemplateStore
    let selection: PaneSelection
    /// The session the selected row of this Mac has (`TerminalSelection.current`),
    /// which is the surface the pane shows for it. Nil when it has none. Read only
    /// while the selection is a row of this Mac, or nothing.
    var localSession: String?
    /// This Mac's own section, for the session the selected row has now and for
    /// whether the row is there at all. Read where the pane is drawn, so the pane is
    /// drawn again with every state, as the pane of a row on another Mac is. Nil is
    /// a store with no state: only a view built without the window has none.
    var localWorkspaces: WorkspaceStore?
    /// The row an awaited action of the local section is for
    /// (`SectionBusy.actingOn`), or nil. When it is the selected row, a row with
    /// nothing to show is on its way to something (`GhosttyPaneState.transit`).
    var localActingOn: UUID?
    /// The stopped screen's Restart, for the row the pane shows, of this Mac or of
    /// another. Handed up to `ContentView` rather than calling a store here, so it
    /// goes through the section's own awaited restart, which the sidebar row's
    /// restart button uses too and which refuses a second press while the first is
    /// not answered (`SectionBusy`).
    let onRestartRow: (RowAddress) -> Void
    /// Whether an action of a connection's section is awaited, which holds that
    /// button. Nil never holds it.
    var remoteBusy: SectionBusyStates?
    /// The selected row of another Mac left its section: the row to select in its
    /// place, or nil for none (`PaneRouter.rowGone`).
    var onRemoteRowGone: (RowAddress, UUID?) -> Void = { _, _ in }
    /// Settings' MCP Restart, handed up to `ContentView`, which owns the server.
    var onRestartMCPServer: () -> Void = {}

    var body: some View {
        // One branch for local and nothing selected, deliberately. They are the same
        // view with a different argument, and splitting them would give SwiftUI two
        // identities: selecting the first terminal after a launch would then dismantle
        // the placeholder's container and re-parent a live surface into a fresh one
        // for no reason.
        switch selection {
        case let .row(row) where row.source != .local:
            remote(row)
        case let .processLog(log):
            ProcessLogView(store: store, log: log)
        case .settings:
            // The same floor the other branches carry. The window's minimum size is
            // built from it, so a panel that asked for its own size would change how
            // small the window can get depending on what is on screen.
            SettingsView(store: store, preferences: preferences,
                         remoteConnections: remoteConnections,
                         remoteWorkspaces: remoteWorkspaces, bells: bells,
                         desktopNotifications: desktopNotifications,
                         ghosttyColors: ghosttyColors,
                         promptTemplates: promptTemplates,
                         onRestartMCPServer: onRestartMCPServer)
                .frame(minWidth: SidebarWidth.paneMinimum,
                       minHeight: SidebarWidth.paneMinimumHeight,
                       maxHeight: .infinity)
        case let .workspaceSettings(id):
            // The same floor again, so which page is up cannot change how small the
            // window can get.
            WorkspaceSettingsView(store: store, project: store.projects.first { $0.id == id })
                // Load bearing. The editors hold per-workspace `@State` (the shell
                // init draft, each row's in-progress edit buffer) seeded from the
                // project in `init`, which SwiftUI ignores on reuse. Switching from
                // one workspace's Edit page to another keeps this one branch's
                // structural identity, so without an id the second workspace would
                // inherit the first's drafts and a Save would write them into the
                // wrong `wietty.json`. Keying to the id gives each workspace its own
                // editor state, the same way the remote pane keys to its session.
                .id(id)
                .frame(minWidth: SidebarWidth.paneMinimum,
                       minHeight: SidebarWidth.paneMinimumHeight,
                       maxHeight: .infinity)
        case .row, .none:
            // A row of this Mac, by the session it has in the store's state as this
            // is drawn, so a row that was restarted is on its new session in the draw
            // that state causes. `TerminalSelection.current` is the same session a
            // main actor turn later, and what is left when no state has the row.
            // Put together by `LocalRowContent.resolve`, which is what is tested.
            let content = LocalRowContent.resolve(
                selected: selection.localRow,
                workspaces: localWorkspaces?.workspaces ?? [],
                last: localSession,
                actingOn: localActingOn,
                agentOfSession: { store.terminal(paneId: $0)?.ref.kind == .claude })
            LocalTerminalView(setupError: terminals.setupError,
                              // Observed: `TerminalStack.surfaceView` reads the
                              // stack's `surfaceChanges`, so a surface that comes
                              // or goes draws the pane again by itself.
                              surfaceView: { terminals.surfaceView(for: $0) },
                              session: content.session,
                              selected: content.selected,
                              exited: content.session.map { store.isSessionExited(sessionId: $0) } ?? false,
                              rowKnown: content.rowKnown,
                              acting: content.acting,
                              isAgent: content.isAgent,
                              onRestart: {
                                  if let row = selection.localRow { onRestartRow(.local(row)) }
                              })
        }
    }

    /// The pane of a row of another Mac. A row of this Mac is not drawn here: it is
    /// the branch above.
    @ViewBuilder private func remote(_ row: RowAddress) -> some View {
        if let panes = terminals.remotePanes, let connection = row.connection,
           remoteConnections.connections.contains(where: { $0.id == connection }) {
            RemoteRowPane(panes: panes, connection: connection, terminal: row.terminal,
                          store: remoteWorkspaces.stores[connection],
                          busy: remoteBusy?.state(for: connection),
                          onRestart: { onRestartRow(row) },
                          onRowGone: { onRemoteRowGone(row, $0) })
                // No id here: `RemoteRowPane` keys what it draws by its row itself,
                // so another row never inherits what was remembered of this one.
                .frame(minWidth: SidebarWidth.paneMinimum,
                       minHeight: SidebarWidth.paneMinimumHeight,
                       maxHeight: .infinity)
        } else if terminals.remotePanes == nil {
            // No surface host or no helper this launch: no terminal, local or
            // remote, can be shown, and the reason is the stack's.
            ContentUnavailableView {
                Label("The internal terminal is unavailable", systemImage: "bolt.slash")
            } description: {
                Text(terminals.setupError ?? "")
            }
            .frame(minWidth: SidebarWidth.paneMinimum,
                   minHeight: SidebarWidth.paneMinimumHeight,
                   maxHeight: .infinity)
        } else {
            // The connection was removed while its terminal was on screen. Same
            // wording as the bar of a pane whose connection is gone at its next
            // attempt (`RemoteReconnectPolicy.connectionRemovedText`), because it is
            // the same situation.
            ContentUnavailableView(RemoteReconnectPolicy.connectionRemovedText, systemImage: "bolt.slash")
                .frame(minWidth: SidebarWidth.paneMinimum,
                       minHeight: SidebarWidth.paneMinimumHeight,
                       maxHeight: .infinity)
        }
    }
}
