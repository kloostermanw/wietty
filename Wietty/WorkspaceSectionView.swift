import SwiftUI
import WiettyShared

/// One sidebar section, drawn from its `WorkspaceStore`: a header, a status line
/// while the store is not connected, and otherwise one `WorkspaceCardView` per
/// workspace of the Mac the store shows. That Mac is another one, over a connection,
/// or this one, over the Unix socket of its own core (`Place`).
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
/// drops a store when it stops it, and the app's one local store, which is never
/// stopped.
struct WorkspaceSectionView: View {
    /// Whose workspaces the section shows, with what only that kind of section has.
    enum Place {
        /// Another Mac's, over a connection: the header carries the connection's
        /// name with Reconnect and Remove.
        case connection(RemoteConnection, onRemove: () -> Void)
        /// This Mac's own. See `LocalSection`.
        case local(LocalSection)
    }

    let store: WorkspaceStore
    let place: Place
    let sections: SectionCollapseState
    /// What the section can do. Built by `ContentView`, which adds what an action
    /// means for the pane.
    let actions: SectionActions
    /// Whether one of those actions is under way. See `SectionBusy`.
    let busy: SectionBusy
    /// The section's management requests, and the message of the last that failed,
    /// drawn under the header until it is dismissed. See `SectionRequests`.
    let requests: SectionRequests
    /// The row of this connection the main window's pane is showing, or nil.
    /// Answered by `ContentView`, which is where the pane's selection lives. Nil for
    /// the local section, which reads its row from the whole selection it is handed
    /// (`LocalSection.selection`), as it reads the marked process row.
    let selectedRow: UUID?
    /// Makes the `liveRow` of one card. Always `liveRow(in:workspace:)` in the app. A
    /// property so that a test can tell which build of a card a row was drawn by,
    /// which is the only thing that shows whether the card was built again.
    var rowReader: @MainActor (WorkspaceStore, UUID) -> (TerminalRow) -> TerminalRow = WorkspaceSectionView.liveRow
    /// Where the insertion line sits while a card is dragged over the section. Moves
    /// on every frame of a drag and writes nothing: the move itself is one request,
    /// on the drop.
    @State private var dropTarget: WorkspaceDropTarget = .none

    /// A section of another Mac.
    ///
    /// - Parameter connection: the connection the store serves, for the header's
    ///   title and the key the section's collapse is stored under.
    init(store: WorkspaceStore, connection: RemoteConnection, sections: SectionCollapseState,
         actions: SectionActions, busy: SectionBusy, requests: SectionRequests, selectedRow: UUID?,
         onRemoveConnection: @escaping () -> Void) {
        self.store = store
        place = .connection(connection, onRemove: onRemoveConnection)
        self.sections = sections
        self.actions = actions
        self.busy = busy
        self.requests = requests
        self.selectedRow = selectedRow
    }

    /// This Mac's own section, on the store of its own core.
    init(store: WorkspaceStore, local: LocalSection, sections: SectionCollapseState,
         actions: SectionActions, busy: SectionBusy, requests: SectionRequests) {
        self.store = store
        place = .local(local)
        self.sections = sections
        self.actions = actions
        self.busy = busy
        self.requests = requests
        selectedRow = nil
    }

    /// Where the collapse of the local section is stored.
    static let localKey = "local"

    var body: some View {
        switch place {
        case let .connection(connection, onRemove):
            let key = "remote-\(connection.id.uuidString)"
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
                    .init(system: "minus.circle", help: "Remove connection", action: onRemove)
                ],
                busy: busy.isBusy
            )
            if !sections.isCollapsed(key) {
                failureBanner
                if let status = Self.statusText(store.state, name: connection.name) {
                    statusLine(status)
                } else {
                    cards(store.workspaces) { card($0) }
                }
            }
        case let .local(local):
            // Drawn only when titled: the section's buttons live in `SidebarTopBar`,
            // so an untitled header would be an empty row. No Reconnect: the store
            // tries again by itself, and there is no other Mac to wait for. No
            // spinner: a local action dims the whole sidebar (`ContentView`).
            if let title = local.header.title {
                SidebarSectionHeaderView(
                    title: title,
                    collapsed: local.header.collapsed,
                    onToggle: { [sections] in
                        sections.setCollapsed(Self.localKey, !sections.isCollapsed(Self.localKey))
                    },
                    buttons: []
                )
            }
            if !local.header.collapsed {
                failureBanner
                if let status = Self.localStatusText(store.state) {
                    statusLine(status)
                } else if store.state == .connected {
                    cards(LocalSection.shown(store.workspaces, visible: local.visible)) {
                        localCard($0, local)
                    }
                }
                // Otherwise the store is connecting, and the section is empty until
                // its first state.
            }
        }
    }

    private func statusLine(_ status: String) -> some View {
        Text(status)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
    }

    /// The message of the section's last failed management request, with the
    /// server's words, and a button that dismisses it. Nothing while there is none.
    @ViewBuilder private var failureBanner: some View {
        if let message = requests.message {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button { [requests] in requests.dismiss() } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    /// The cards of a section, with a divider between two. Where the store manages
    /// (`supportsManagement`) each card is also a place to drop a dragged card
    /// before, and a zone under the last takes one to the end: a drop is one
    /// `workspace.move` (`SectionActions.moveWorkspace`). A store of a Mac of 2.1.0
    /// has no move, and its cards are not draggable.
    @ViewBuilder
    private func cards<Card: View>(_ workspaces: [Workspace],
                                   @ViewBuilder card: @escaping (Workspace) -> Card) -> some View {
        let move = Self.reorder(on: store, actions: actions)
        let dropTarget = $dropTarget
        ForEach(workspaces) { workspace in
            if let move {
                card(workspace)
                    .overlay(alignment: .top) {
                        WorkspaceInsertionIndicator()
                            .opacity(dropTarget.wrappedValue.indicatesBefore(workspace.id) ? 1 : 0)
                    }
                    .draggable(workspace.id.uuidString)
                    .dropDestination(for: String.self) { items, _ in
                        dropTarget.wrappedValue = .none
                        guard let dragged = Self.droppedWorkspace(items, in: store.workspaces) else { return false }
                        move(dragged, workspace.id)
                        return true
                    } isTargeted: { targeted in
                        if targeted {
                            dropTarget.wrappedValue = .before(workspace.id)
                        } else if dropTarget.wrappedValue.indicatesBefore(workspace.id) {
                            dropTarget.wrappedValue = .none
                        }
                    }
            } else {
                card(workspace)
            }
            if workspace.id != workspaces.last?.id {
                Divider()
            }
        }
        if let move {
            Color.clear
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
                .overlay(alignment: .top) {
                    WorkspaceInsertionIndicator()
                        .opacity(dropTarget.wrappedValue.indicatesEnd ? 1 : 0)
                }
                .dropDestination(for: String.self) { items, _ in
                    dropTarget.wrappedValue = .none
                    guard let dragged = Self.droppedWorkspace(items, in: store.workspaces) else { return false }
                    move(dragged, nil)
                    return true
                } isTargeted: { targeted in
                    let current = dropTarget.wrappedValue
                    dropTarget.wrappedValue = targeted ? .end : (current.indicatesEnd ? .none : current)
                }
        }
    }

    /// How a section reorders its cards, or nil for one that does not: a drop is a
    /// move only where the store manages (`supportsManagement`) and the section has
    /// the action. Static so a test can ask without a window.
    static func reorder(on store: WorkspaceStore,
                        actions: SectionActions) -> ((_ dragged: UUID, _ before: UUID?) -> Void)? {
        store.supportsManagement ? actions.moveWorkspace : nil
    }

    /// The workspace a drop carries, or nil for a drop the section refuses: a payload
    /// that is no workspace id, or the id of a workspace this section's store does not
    /// have (a card dragged from another section). A refused drop sends nothing, and
    /// the card goes back where it came from.
    nonisolated static func droppedWorkspace(_ items: [String], in workspaces: [Workspace]) -> UUID? {
        guard let first = items.first, let dragged = UUID(uuidString: first),
              workspaces.contains(where: { $0.id == dragged }) else { return nil }
        return dragged
    }

    /// No extras: processes, tests, checks, freshness and the config flags are the
    /// serving Mac's own, and the channel does not carry them.
    ///
    /// Every closure the card is handed captures the section's actions or an id, and
    /// never a workspace or a row: a card that compares equal is not built again, so
    /// what it holds has to be right for as long as its ids are.
    private func card(_ workspace: Workspace) -> some View {
        let id = workspace.id
        let toggle = actions.toggleWorkspaceCollapsed
        return WorkspaceCardView(
            workspace: workspace,
            // The serving Mac's, as every viewer sees it (D1).
            collapsed: workspace.collapsed,
            actions: actions,
            liveRow: rowReader(store, id),
            selectedRow: selectedRow,
            // The actions act on this store, so a card of another store is another card.
            actingOn: ObjectIdentifier(store),
            agents: store.agents,
            management: .make(store: store, workspace: workspace),
            onToggleCollapsed: { toggle?(id) }
        )
        .equatable()
        .disabled(busy.isBusy)
    }

    // MARK: The local section

    /// A card of this Mac: the workspace and its rows from the store, as every
    /// section has them, and beside them what the channel does not carry
    /// (`LocalWorkspaceExtras`).
    ///
    /// The closure the card keeps captures the section's own action and an id, and
    /// no workspace, as in `card(_:)`.
    private func localCard(_ workspace: Workspace, _ local: LocalSection) -> some View {
        let id = workspace.id
        let toggle = actions.toggleWorkspaceCollapsed
        return WorkspaceCardView(
            workspace: workspace,
            // The core's, as every viewer of this Mac sees it (D1).
            collapsed: workspace.collapsed,
            actions: actions,
            extras: local.extras,
            // What ticks for a row is read in the row's own leaf view, from the store.
            liveRow: rowReader(store, id),
            // The same selection the pane is drawn from, so the highlighted row and
            // the terminal on screen cannot disagree.
            selectedRow: local.selection.localRow,
            // A process row is marked while its log is in the pane, the same way a
            // terminal row is marked while its terminal is.
            selectedProcess: ContentView.selectedProcess(local.selection, in: id),
            // Read from disk, so read here, each time the section is drawn.
            syncEnabled: local.extras.isSyncEnabled(id),
            actingOn: ObjectIdentifier(store),
            agents: store.agents,
            management: .make(store: store, workspace: workspace),
            onToggleCollapsed: { toggle?(id) }
        )
        // Compared on what does not tick, so a card whose own content is the same is
        // not drawn again when this section is.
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

    /// The same line for the local store, with two differences.
    ///
    /// `connecting` has none: at launch the section is empty for the moment it takes
    /// the first state to arrive, and a line that flashed by would say nothing. Every
    /// other state is said, because a local store that stays without its core is a
    /// fault worth seeing: `unreachable` in the words a remote section has.
    ///
    /// `incompatible` cannot name a Mac to update, since both ends are this app. It
    /// can only happen to a window whose core is another build, and says so.
    static func localStatusText(_ state: WorkspaceStoreState) -> String? {
        switch state {
        case .connecting, .connected: return nil
        case let .incompatible(server, client):
            return "Incompatible: Wietty's core speaks version \(server) of the control channel, "
                + "and this window version \(client). Quit Wietty and open it again."
        case .unauthorized, .unreachable: return statusText(state, name: "This Mac")
        }
    }
}

/// What only this Mac's own section has, beside its store: the things the control
/// channel does not carry yet, and what the window keeps for the section.
///
/// Every member is a value the section is drawn from or an action it calls. Built by
/// `ContentView` each time it is drawn, so a change in one of the values draws the
/// section again.
@MainActor
struct LocalSection {
    /// The title, drawn only while there is a remote section to tell this one from,
    /// and whether the section is collapsed.
    let header: LocalSectionHeader
    let extras: LocalWorkspaceExtras
    /// The workspaces the active group shows, or nil for all of them. A group is
    /// this Mac's own filing, which the channel does not carry, so the section is
    /// told which ids to draw. See `WorkspaceGroupMenu.visibleIds`.
    let visible: Set<UUID>?
    /// What the pane shows, for the row and the process row a card marks.
    let selection: PaneSelection
    /// Raised each time "Enable config sync" is used. Whether a workspace syncs is
    /// read from disk when the section is drawn, and writing the file changes
    /// nothing the section observes. Not read: a value that differs is what makes
    /// the section be drawn again.
    let syncEnabledAt: Int

    /// The workspaces a section draws out of a state: all of them in the order they
    /// were served, which is the order of the sidebar, or those of the active group.
    nonisolated static func shown(_ workspaces: [Workspace], visible: Set<UUID>?) -> [Workspace] {
        guard let visible else { return workspaces }
        return workspaces.filter { visible.contains($0.id) }
    }
}
