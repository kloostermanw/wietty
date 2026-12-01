import SwiftUI
import WiettyShared

/// One remote connection's sidebar section: a header, a status line while the connection
/// is not up, and otherwise the same `WorkspaceCardView` the local section uses.
///
/// This is a separate view for a reason that is easy to miss: `RemoteWorkspaceStore` is an
/// `ObservableObject` held inside `RemoteWorkspacesController`, and a nested observable's
/// changes do not redraw a view that only observes the controller. Observing the store
/// here is what makes pushed snapshots appear.
struct RemoteSectionView: View {
    @ObservedObject var store: RemoteWorkspaceStore
    let sections: SectionCollapseState
    let onRemoveConnection: () -> Void
    /// A tap on a row or its play button. Handed up to `ContentView`, which asks the
    /// other Mac to start the row, shows the session it answers with in the pane,
    /// and answers that session here, or nil when the row could not be started.
    let onAttach: (TerminalRow) async -> String?
    /// A row's restart button. Handed up to `ContentView`, which makes the call and
    /// holds a second press for the same session, as it does for the pane's stopped
    /// screen.
    let onRestart: (TerminalRow) -> Void
    /// The session of this connection the main window's pane is showing, or nil.
    /// Answered by `ContentView`, which is where the pane's selection lives.
    let selectedSession: String?

    private var key: String { "remote-\(store.connection.id.uuidString)" }

    /// Where one workspace card's collapse is stored.
    ///
    /// Both ids, because a workspace id is only unique on the Mac that owns it: two
    /// connections can serve a workspace carrying the same id (the same folder cloned
    /// onto a second Mac, or a restored backup), and collapsing one card must not
    /// collapse the other's.
    ///
    /// The string itself is a `UserDefaults` compatibility surface, and
    /// `RemoteCardCollapseTests.keyHasTheStoredShape` pins it for that reason:
    /// changing the prefix, the separator or the order of the two ids forgets every
    /// card anyone has expanded, on the next launch, with nothing in the app to
    /// notice. Static so a test can ask for a key without building the view.
    static func cardKey(connectionId: UUID, workspaceId: UUID) -> String {
        "remote-card-\(connectionId.uuidString)-\(workspaceId.uuidString)"
    }

    var body: some View {
        SidebarSectionHeaderView(
            title: store.connection.name,
            collapsed: sections.isCollapsed(key),
            onToggle: { sections.setCollapsed(key, !sections.isCollapsed(key)) },
            buttons: [
                .init(system: "arrow.clockwise", help: "Reconnect",
                      action: { store.stop(); store.start() }),
                .init(system: "minus.circle", help: "Remove connection", action: onRemoveConnection)
            ]
        )
        if !sections.isCollapsed(key) {
            if store.state == .connected {
                let workspaces = RemoteProjectAdapter.workspaces(store.workspaces)
                ForEach(workspaces) { workspace in
                    card(workspace)
                    if workspace.id != workspaces.last?.id {
                        Divider()
                    }
                }
            } else {
                Text(Self.stateText(store.state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            if let error = store.lastActionError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
    }

    /// No extras: processes, tests, checks, freshness and the config flags are the
    /// serving Mac's own, and the protocol does not carry them.
    private func card(_ workspace: Workspace) -> some View {
        WorkspaceCardView(
            workspace: workspace,
            collapsed: isCardCollapsed(workspace.id),
            actions: actions,
            // No `liveRow`: the rows of the old snapshot are complete, so the card
            // compares all of each and is drawn again when any of it changes.
            selectedSession: selectedSession,
            // The actions act on this store, so a card of another store is another card.
            actingOn: ObjectIdentifier(store),
            onToggleCollapsed: { toggleCollapsed(workspace.id) }
        )
        .equatable()
    }

    /// What this section can do: the six actions the other Mac has a route for, and
    /// nothing else. There is no remote equivalent to rename, remove, config sync or
    /// process control, so those members are nil and the card offers no item for them.
    ///
    /// TEMPORARY. The six are wrappers around the old `RemoteWorkspaceStore`, which
    /// sends a request and answers nothing, except for `activate`. A failure is said
    /// in `lastActionError`, drawn as the red caption under the section. Task 10
    /// replaces them with the six awaited actions of a `WorkspaceStore`.
    ///
    /// Not private, so a test can read what a remote section offers from the section
    /// itself.
    var actions: SectionActions {
        SectionActions(
            openTerminal: { workspace in
                store.openTerminal(workspaceId: workspace.id)
                throw SectionActionFailure.unanswered
            },
            openClaude: { workspace in
                store.openClaude(workspaceId: workspace.id)
                throw SectionActionFailure.unanswered
            },
            activate: { row, _ in
                guard let session = await onAttach(row) else { throw SectionActionFailure.failed }
                return session
            },
            restart: { row, _ in
                onRestart(row)
                throw SectionActionFailure.unanswered
            },
            // Ends the session and keeps the row, as a local stop does. A serving Mac
            // from before the route answers 404, which the caption reports.
            stop: { row, _ in store.stopSession(sessionId: row.session) },
            close: { row, _ in store.close(sessionId: row.session) }
        )
    }

    /// A card nobody has toggled starts collapsed, unlike a section header and
    /// unlike a local card: a connection can serve a dozen workspaces, and drawing
    /// them all open pushes the Local section off the top of the sidebar.
    private func isCardCollapsed(_ workspaceId: UUID) -> Bool {
        sections.isCollapsed(Self.cardKey(connectionId: store.connection.id,
                                          workspaceId: workspaceId),
                             default: true)
    }

    /// The collapse is a preference of the Mac doing the viewing, stored here and
    /// never sent upstream: the serving Mac has its own idea of which of its cards
    /// are open, and one viewer must not rearrange another's sidebar.
    private func toggleCollapsed(_ id: UUID) {
        sections.setCollapsed(Self.cardKey(connectionId: store.connection.id, workspaceId: id),
                              !isCardCollapsed(id))
    }

    static func stateText(_ state: RemoteConnectionState) -> String {
        switch state {
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .unauthorized: return "Unauthorized: check the connection's token."
        case .unreachable: return "Unreachable. Retrying…"
        }
    }
}
