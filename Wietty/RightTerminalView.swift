import SwiftUI
import WiettyCore
import WiettyShared

/// The right half of the main window: whatever is selected, and nothing else.
///
/// Four things can be drawn here and they are not interchangeable. A terminal row, of
/// this Mac or of another, is a libghostty surface fed from the serving Mac's stream
/// (`TerminalPaneView`), which exists only while it is on screen (`TerminalPanes`). A
/// job's log is drawn from the feed the pane holds while it is on screen
/// (`ProcessLogView`, `LogPaneModel`). Settings is a
/// form (`SettingsView`), here rather than in a window of its own, and one
/// workspace's own page (`WorkspaceSettingsView`) is there beside it. This view is
/// the seam, and it holds nothing itself: for a terminal it chooses the row, and the
/// pane decides the rest.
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
    /// This Mac's own section, for the session the selected row has now and for
    /// whether the row is there at all. Read where the pane is drawn, so the pane is
    /// drawn again with every state, as the pane of a row on another Mac is. Nil is
    /// a store with no state: only a view built without the window has none.
    var localWorkspaces: WorkspaceStore?
    /// The local section's busy state (`SectionBusy`): an awaited action on the
    /// selected row of this Mac holds back its stopped screen
    /// (`TerminalPaneContent.transit`).
    var localBusy: SectionBusy?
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
    /// The management of a section's workspaces (its store, its requests, whether the
    /// store is still the section's), or nil for a section that is gone. What the Edit
    /// workspace page of that section is built on, and, for the local section, the
    /// Settings page's server fields.
    let workspaceManagement: (SectionSource) -> WorkspaceManagement?
    /// How many times a log was opened (`PaneRouter.logOpens`). Part of what the log
    /// pane follows, so Open log on the log already shown asks `logPane` again, which
    /// tries a dead feed again and keeps a live one.
    var logOpens: Int = 0

    /// The feed of the log on screen, if any. Held here rather than in the log's view,
    /// so the pane decides when it changes: with the selection, and with the section's
    /// store, which an edited connection replaces.
    @State private var logPane = LogPaneModel()

    var body: some View {
        content
            .onChange(of: LogPaneKey(log: shownLog, store: shownLogStore.map(ObjectIdentifier.init),
                                     opens: logOpens),
                      initial: true) {
                logPane.show(shownLog, store: shownLogStore)
            }
            .onDisappear { logPane.show(nil, store: nil) }
    }

    /// What `logPane` is asked to show, as a value `onChange` can compare: the store by
    /// identity, so a replaced store is a change even for the same log.
    private struct LogPaneKey: Equatable {
        let log: ProcessLogRef?
        let store: ObjectIdentifier?
        let opens: Int
    }

    private var shownLog: ProcessLogRef? {
        guard case let .processLog(log) = selection else { return nil }
        return log
    }

    /// The store of the section serving the log on screen, or nil.
    private var shownLogStore: WorkspaceStore? {
        switch shownLog?.section {
        case nil: return nil
        case .local: return localWorkspaces
        case let .connection(id): return remoteWorkspaces.stores[id]
        }
    }

    @ViewBuilder
    private var content: some View {
        switch selection {
        case let .row(row) where !connectionExists(row):
            // The connection was removed while its terminal was on screen. Same
            // wording as the refusal of a pane whose connection is gone at its next
            // attempt (`RemoteReconnectPolicy.connectionRemovedText`), because it is
            // the same situation.
            ContentUnavailableView(RemoteReconnectPolicy.connectionRemovedText, systemImage: "bolt.slash")
                .frame(minWidth: SidebarWidth.paneMinimum,
                       minHeight: SidebarWidth.paneMinimumHeight,
                       maxHeight: .infinity)
        case let .processLog(log):
            // Until `onChange` has run for this selection the model may still hold the
            // feed of the log shown before; that one is not drawn under this log's name.
            ProcessLogView(feed: logPane.feed.flatMap { $0.job == log.job ? $0 : nil })
        case .settings:
            // The same floor the pane carries. The window's minimum size is built
            // from it, so a panel that asked for its own size would change how small
            // the window can get depending on what is on screen.
            settings
                .frame(minWidth: SidebarWidth.paneMinimum,
                       minHeight: SidebarWidth.paneMinimumHeight,
                       maxHeight: .infinity)
        case let .workspaceSettings(page):
            // Any section's page, from that section's store. The same floor again, so
            // which page is up cannot change how small the window can get.
            workspaceSettings(page)
                // Load bearing. The editors hold per workspace `@State` (the shell init
                // draft, each row's form while it is open), which SwiftUI keeps when the
                // view is reused. Switching from one workspace's page to another keeps
                // this one branch's structural identity, so without an id the second
                // workspace would inherit the first's drafts and a Save would send them
                // for the wrong workspace. Keyed by the whole address: the same id in
                // two sections is two workspaces.
                .id(page)
                .frame(minWidth: SidebarWidth.paneMinimum,
                       minHeight: SidebarWidth.paneMinimumHeight,
                       maxHeight: .infinity)
        case let .row(row):
            pane(row)
        case .none:
            pane(nil)
        }
    }

    /// The Settings page, on the local section's store and requests. The window always
    /// has a local section; only a view built without one draws the line the page draws
    /// for an unreachable server, alone.
    @ViewBuilder private var settings: some View {
        if let local = workspaceManagement(.local) {
            SettingsView(store: store, local: local.store, requests: local.requests,
                         preferences: preferences,
                         remoteConnections: remoteConnections,
                         remoteWorkspaces: remoteWorkspaces, bells: bells,
                         desktopNotifications: desktopNotifications,
                         ghosttyColors: ghosttyColors,
                         promptTemplates: promptTemplates)
        } else {
            ContentUnavailableView(ServerSettingsContent.unreachableText, systemImage: "bolt.horizontal.circle")
        }
    }

    /// The Edit workspace page of `page`, on its section's management.
    func workspaceSettings(_ page: WorkspaceAddress) -> WorkspaceSettingsHost {
        WorkspaceSettingsHost(address: page, management: workspaceManagement(page.section))
    }

    /// Whether the section of a row is still there: always for a row of this Mac.
    private func connectionExists(_ row: RowAddress) -> Bool {
        guard let connection = row.connection else { return true }
        return remoteConnections.connections.contains { $0.id == connection }
    }

    /// The pane of a row, of this Mac or of another, or of none for the placeholder.
    /// What differs by section is only where its state, its busy state and its
    /// Restart come from; the pane does the rest.
    private func pane(_ row: RowAddress?) -> some View {
        let local = row?.connection == nil
        return TerminalPaneView(
            panes: terminals.panes,
            setupError: terminals.setupError,
            row: row,
            store: row.flatMap { row in row.connection.map { remoteWorkspaces.stores[$0] } ?? localWorkspaces },
            // Only this Mac knows that one of its sessions exited.
            exited: local ? { store.isSessionExited(sessionId: $0) } : { _ in false },
            busy: row.flatMap { row in row.connection.map { remoteBusy?.state(for: $0) } ?? localBusy },
            agentOfSession: local ? { store.terminal(paneId: $0)?.ref.kind == .claude } : { _ in false },
            onRestart: { if let row { onRestartRow(row) } },
            // A row of this Mac that left is replaced by `TerminalSelection`, by the
            // same rule, also while something covers the pane.
            onRowGone: { next in if let row, !local { onRemoteRowGone(row, next) } })
    }
}

/// The Edit workspace page of one section, built on that section's store and requests.
/// The section's banner is read here, in this view's own body, so a refusal redraws the
/// page and nothing above it; the page reads the store in its own.
struct WorkspaceSettingsHost: View {
    let address: WorkspaceAddress
    let management: WorkspaceManagement?

    var body: some View { page }

    /// The page as this host draws it now.
    var page: WorkspaceSettingsView {
        WorkspaceSettingsView(
            store: management?.store, address: address,
            edits: management.map {
                ConfigEdits.make(store: $0.store, requests: $0.requests, workspace: address.workspace,
                                 reports: $0.storeIsCurrent)
            },
            banner: management?.requests.message)
    }
}
