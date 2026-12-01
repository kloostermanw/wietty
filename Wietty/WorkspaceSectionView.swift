import SwiftUI
import WiettyShared

/// One connection's sidebar section, drawn from its `WorkspaceStore`: a header, a
/// status line while the store is not connected, and otherwise one
/// `WorkspaceCardView` per workspace of the other Mac.
///
/// The store is `@Observable`, so this body reads it directly and runs again for
/// every state it is sent. A state replaces the whole list, also when one title
/// changed, so the cards are built to stay as they are through that
/// (`WorkspaceCardView`, issue #60): each is compared on what does not tick, and its
/// rows read what does from the store themselves, through `liveRow`.
///
/// `workspaces` is only current while the store is `.connected`, so the cards are
/// drawn in that state alone. The store must be one that runs: a stopped store keeps
/// the state it had. `ContentView` hands over the stores of the controller, which
/// drops a store when it stops it.
struct WorkspaceSectionView: View {
    let store: WorkspaceStore
    /// The connection the store serves, for the header's title and the keys the
    /// collapse is stored under.
    let connection: RemoteConnection
    let sections: SectionCollapseState
    /// What the section can do. Built by `ContentView`, which adds what an action
    /// means for the pane.
    let actions: SectionActions
    /// Whether one of those actions is under way. See `SectionBusy`.
    let busy: SectionBusy
    /// The session of this connection the main window's pane is showing, or nil.
    /// Answered by `ContentView`, which is where the pane's selection lives.
    let selectedSession: String?
    let onRemoveConnection: () -> Void
    /// Makes the `liveRow` of one card. Always `liveRow(in:workspace:)` in the app. A
    /// property so that a test can tell which build of a card a row was drawn by,
    /// which is the only thing that shows whether the card was built again.
    var rowReader: @MainActor (WorkspaceStore, UUID) -> (TerminalRow) -> TerminalRow = WorkspaceSectionView.liveRow

    private var key: String { "remote-\(connection.id.uuidString)" }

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
            title: connection.name,
            collapsed: sections.isCollapsed(key),
            onToggle: { [sections, key] in sections.setCollapsed(key, !sections.isCollapsed(key)) },
            buttons: [
                // Not disabled while an action is awaited: this is the way out of a
                // Mac that does not answer.
                // Stopping the store fails the action under way with a lost
                // connection, which the user asked for: `abandon` says so, and no
                // alert follows.
                .init(system: "arrow.clockwise", help: "Reconnect",
                      action: { [store, busy] in busy.abandon(); store.stop(); store.start() }),
                .init(system: "minus.circle", help: "Remove connection", action: onRemoveConnection)
            ],
            busy: busy.isBusy
        )
        if !sections.isCollapsed(key) {
            if let status = Self.statusText(store.state, name: connection.name) {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            } else {
                let workspaces = store.workspaces
                ForEach(workspaces) { workspace in
                    card(workspace)
                    if workspace.id != workspaces.last?.id {
                        Divider()
                    }
                }
            }
        }
    }

    /// No extras: processes, tests, checks, freshness and the config flags are the
    /// serving Mac's own, and the channel does not carry them.
    ///
    /// Every closure the card is handed captures the store, the collapse state or an
    /// id, and never a workspace or a row: a card that compares equal is not built
    /// again, so what it holds has to be right for as long as its ids are.
    private func card(_ workspace: Workspace) -> some View {
        let cardKey = Self.cardKey(connectionId: connection.id, workspaceId: workspace.id)
        return WorkspaceCardView(
            workspace: workspace,
            collapsed: Self.isCardCollapsed(sections, cardKey),
            actions: actions,
            liveRow: rowReader(store, workspace.id),
            selectedSession: selectedSession,
            // The actions act on this store, so a card of another store is another card.
            actingOn: ObjectIdentifier(store),
            onToggleCollapsed: { [sections] in
                sections.setCollapsed(cardKey, !Self.isCardCollapsed(sections, cardKey))
            }
        )
        .equatable()
        .disabled(busy.isBusy)
    }

    /// A row as the store has it now, looked up by its id in its workspace. Called in
    /// the row's leaf view, which reads `store.workspaces` by it and so is drawn again
    /// for every state, where the card is not. A row that has gone since is answered
    /// as it was handed in: its card is about to be drawn without it.
    static func liveRow(in store: WorkspaceStore, workspace: UUID) -> (TerminalRow) -> TerminalRow {
        { [store] row in
            store.workspaces.first { $0.id == workspace }?.terminals.first { $0.id == row.id } ?? row
        }
    }

    /// A card nobody has toggled starts collapsed, unlike a section header and
    /// unlike a local card: a connection can serve a dozen workspaces, and drawing
    /// them all open pushes the Local section off the top of the sidebar.
    ///
    /// The collapse is a preference of the Mac doing the viewing, stored here and
    /// never sent upstream: the serving Mac has its own idea of which of its cards
    /// are open, and one viewer must not rearrange another's sidebar.
    private static func isCardCollapsed(_ sections: SectionCollapseState, _ cardKey: String) -> Bool {
        sections.isCollapsed(cardKey, default: true)
    }

    /// The line under the header for a store that is not connected, or nil for one
    /// that is, which draws its cards.
    ///
    /// - Parameter name: the connection's name, for the one state that says which
    ///   Mac to do something on.
    static func statusText(_ state: WorkspaceStoreState, name: String) -> String? {
        switch state {
        case .connected: return nil
        case .connecting: return "Connecting…"
        case .unauthorized: return "Unauthorized: check the connection's token."
        case .unreachable: return "Unreachable. Retrying…"
        case let .incompatible(server, client):
            // 0 stands for a server that has no control channel at all: one from
            // before it, which answers 404 to the probe.
            if server == 0 {
                return "Incompatible: \(name) has no control channel, and this Mac speaks "
                    + "version \(client) of it. Update Wietty on \(name)."
            }
            let side = server > client ? "this Mac" : name
            return "Incompatible: \(name) speaks version \(server) of the control channel, "
                + "and this Mac version \(client). Update Wietty on \(side)."
        }
    }
}
