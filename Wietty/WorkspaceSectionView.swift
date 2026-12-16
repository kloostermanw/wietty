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
    /// What the header's group picker does: select a group, and open Manage groups….
    /// Offered only where the store manages (`groupItems(of:)`).
    let groupActions: SectionGroupActions
    /// The row of this connection the main window's pane is showing, or nil.
    /// Answered by `ContentView`, which is where the pane's selection lives. Nil for
    /// the local section, which reads its row from the whole selection it is handed
    /// (`LocalSection.selection`), as it reads the marked process row.
    let selectedRow: UUID?
    /// What the main window's pane shows, for the process row a card of another Mac
    /// marks while its log is on screen. `.none` for the local section, which reads
    /// it from `LocalSection.selection`.
    var selection: PaneSelection = .none
    /// Makes the `liveRow` of one card. Always `liveRow(in:workspace:)` in the app. A
    /// property so that a test can tell which build of a card a row was drawn by,
    /// which is the only thing that shows whether the card was built again.
    var rowReader: @MainActor (WorkspaceStore, UUID) -> (TerminalRow) -> TerminalRow = WorkspaceSectionView.liveRow
    /// Makes the `liveJob` of one card. Always `liveJob(in:workspace:)` in the app; a
    /// property for the same reason as `rowReader`.
    var jobReader: @MainActor (WorkspaceStore, UUID) -> (JobKind, JobRow) -> JobRow = WorkspaceSectionView.liveJob
    /// Where the insertion line sits while a card is dragged over the section. Moves
    /// on every frame of a drag and writes nothing: the move itself is one request,
    /// on the drop.
    @State private var dropTarget: WorkspaceDropTarget = .none

    /// A section of another Mac.
    ///
    /// - Parameter connection: the connection the store serves, for the header's
    ///   title and the key the section's collapse is stored under.
    init(store: WorkspaceStore, connection: RemoteConnection, sections: SectionCollapseState,
         actions: SectionActions, busy: SectionBusy, requests: SectionRequests,
         groupActions: SectionGroupActions, selectedRow: UUID?,
         selection: PaneSelection = .none,
         onRemoveConnection: @escaping () -> Void) {
        self.store = store
        place = .connection(connection, onRemove: onRemoveConnection)
        self.sections = sections
        self.actions = actions
        self.busy = busy
        self.requests = requests
        self.groupActions = groupActions
        self.selectedRow = selectedRow
        self.selection = selection
    }

    /// This Mac's own section, on the store of its own core.
    init(store: WorkspaceStore, local: LocalSection, sections: SectionCollapseState,
         actions: SectionActions, busy: SectionBusy, requests: SectionRequests,
         groupActions: SectionGroupActions) {
        self.store = store
        place = .local(local)
        self.sections = sections
        self.actions = actions
        self.busy = busy
        self.requests = requests
        self.groupActions = groupActions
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
                ] + Self.addButtons(supportsManagement: store.supportsManagement, add: groupActions.add),
                busy: busy.isBusy,
                groupPicker: groupPicker
            )
            if !sections.isCollapsed(key) {
                failureBanner
                if let status = Self.statusText(store.state, name: connection.name) {
                    statusLine(status)
                } else {
                    cards(Self.shown(store.workspaces, groups: store.groups)) {
                        card($0, source: .connection(connection.id), selectedRow: selectedRow,
                             selection: selection)
                    }
                }
            }
        case let .local(local):
            // Drawn when titled, or untitled to hold the group picker and the `+`
            // (refresh is in `SidebarTopBar`), so with no picker an untitled header
            // would be an empty row. No Reconnect: the store tries again by
            // itself, and there is no other Mac to wait for. No spinner: a local
            // action dims the whole sidebar (`ContentView`).
            let picker = Self.localGroupItems(of: store).map {
                SectionGroupPicker(items: $0, actions: groupActions)
            }
            if local.header.title != nil || picker != nil {
                SidebarSectionHeaderView(
                    title: local.header.title,
                    collapsed: local.header.collapsed,
                    onToggle: { [sections] in
                        sections.setCollapsed(Self.localKey, !sections.isCollapsed(Self.localKey))
                    },
                    buttons: Self.localAddButtons(store: store, add: groupActions.add),
                    groupPicker: picker
                )
            }
            if !local.header.collapsed {
                failureBanner
                if let status = Self.localStatusText(store.state, offer: local.startOffer) {
                    statusLine(status)
                    if Self.localOffersStart(store.state, offer: local.startOffer) {
                        Button(ServerLoss.startTitle, action: local.onStartServer)
                            .controlSize(.small)
                            .disabled(local.starting)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                    }
                } else if store.state == .connected {
                    cards(Self.shown(store.workspaces, groups: store.groups)) {
                        card($0, source: .local, selectedRow: local.selection.localRow,
                             selection: local.selection)
                    }
                }
                // Otherwise the store is connecting, and the section is empty until
                // its first state.
            }
        }
    }

    /// The header's `+`, which opens the directory browser, where the store manages
    /// (`supportsManagement`): a Mac of 2.1.0 cannot create a workspace over the channel.
    static func addButtons(supportsManagement: Bool, add: @escaping () -> Void)
        -> [SidebarSectionHeaderView.ButtonSpec] {
        supportsManagement ? [.init(system: "plus", help: "Add workspace", action: add)] : []
    }

    /// The local header's `+`: only while the store is connected, since what it browses
    /// is the folders of a server that may be gone.
    static func localAddButtons(store: WorkspaceStore, add: @escaping () -> Void)
        -> [SidebarSectionHeaderView.ButtonSpec] {
        addButtons(supportsManagement: store.supportsManagement && store.state == .connected,
                   add: add)
    }

    /// The local header's picker entries: none while the store is not connected, which
    /// keeps the groups of a server that is gone.
    static func localGroupItems(of store: WorkspaceStore) -> [WorkspaceGroupMenuItem]? {
        store.state == .connected ? groupItems(of: store) : nil
    }

    /// The header's group picker, or nil where the store does not manage.
    private var groupPicker: SectionGroupPicker? {
        guard let items = Self.groupItems(of: store) else { return nil }
        return SectionGroupPicker(items: items, actions: groupActions)
    }

    /// The picker's entries ("All", then the groups, the selected one checked), or
    /// nil for a store without a `groups` part: a Mac of 2.1.0 has no groups, so its
    /// section has no picker and no filter (D7).
    static func groupItems(of store: WorkspaceStore) -> [WorkspaceGroupMenuItem]? {
        guard let groups = store.groups else { return nil }
        return WorkspaceGroupMenu.items(groups: groups.groups, selected: groups.selected)
    }

    /// The workspaces a section draws out of a state: those of its own selected
    /// group, in the order they were served, which is the order of the sidebar. All
    /// of them under "All", and for a store without a `groups` part (D3, D7). The
    /// filter hides cards without removing anything, so a hidden workspace's
    /// terminal keeps running and the pane is left undisturbed.
    nonisolated static func shown(_ workspaces: [Workspace], groups: GroupList?) -> [Workspace] {
        guard let selected = groups?.selected else { return workspaces }
        let visible = WorkspaceGroupMenu.visibleIds(workspaces, selected: selected)
        return workspaces.filter { visible.contains($0.id) }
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

    /// A card of the section, this Mac's or another's: the workspace, its rows, its
    /// jobs and its config from the store, as every section has them. The two kinds
    /// differ only by which section the pane's selection is read for, and by
    /// `isLocal`.
    ///
    /// Every closure the card is handed captures the section's actions or an id, and
    /// never a workspace or a row: a card that compares equal is not built again, so
    /// what it holds has to be right for as long as its ids are.
    ///
    /// - Parameters:
    ///   - source: the section the card is in, for the process row that is marked.
    ///   - selectedRow: the row of this section the pane is showing.
    ///   - selection: what the pane shows, for the marked process row.
    private func card(_ workspace: Workspace, source: SectionSource, selectedRow: UUID?,
                      selection: PaneSelection) -> some View {
        let id = workspace.id
        let toggle = actions.toggleWorkspaceCollapsed
        let cardJobs = Self.cardJobs(of: store, workspace: id, actions: actions)
        return WorkspaceCardView(
            workspace: workspace,
            // The serving Mac's, as every viewer sees it (D1).
            collapsed: workspace.collapsed,
            // The jobs only where the store has a `jobs` part (D8), the config actions
            // only where it has a `config` part (`cardJobs`).
            actions: cardJobs.actions,
            // Nil for a workspace the part does not list: unknown, not "sync off".
            config: CardConfig.make(store.config(of: id)),
            isLocal: source == .local,
            jobs: cardJobs.jobs,
            liveJob: jobReader(store, id),
            // What ticks for a row is read in the row's own leaf view, from the store.
            liveRow: rowReader(store, id),
            selectedRow: selectedRow,
            // A process row is marked while its log is in the pane, the same way a
            // terminal row is marked while its terminal is.
            selectedProcess: ContentView.selectedProcess(selection, in: id, section: source),
            // The actions act on this store, so a card of another store is another card.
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

    /// What a card of `store` is handed of the jobs: the workspace's entry of the
    /// store's `jobs` part, and the section's actions with `jobs` only where the
    /// store has that part (`withJobs(of:)`), and `config` only where it has a `config`
    /// part (`withConfig(of:)`).
    struct CardJobs {
        let jobs: JobWorkspace?
        let actions: SectionActions
    }

    static func cardJobs(of store: WorkspaceStore, workspace: UUID, actions: SectionActions) -> CardJobs {
        CardJobs(jobs: store.jobs(of: workspace), actions: actions.withJobs(of: store).withConfig(of: store))
    }

    /// A process's or a test's row as the store has it now, looked up by kind and
    /// name in its workspace's entry of the `jobs` part. Called in the row's leaf
    /// (`LiveJobLeaf`), which reads `store.jobs` by it and so runs for every `jobs`
    /// part, where the card does not. A row that has gone since is answered as it was
    /// handed in: its card is about to be drawn without it.
    static func liveJob(in store: WorkspaceStore, workspace: UUID) -> (JobKind, JobRow) -> JobRow {
        { [store] kind, row in
            guard let entry = store.jobs(of: workspace) else { return row }
            let rows: [JobRow]
            switch kind {
            case .process: rows = entry.processes
            case .test: rows = entry.tests
            case .check: rows = entry.checks
            }
            return rows.first { $0.name == row.name } ?? row
        }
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

    /// Whether the local section draws Start Server: only under the offer's own line, which
    /// an unreachable or unauthorized store says (`localStatusText`), never under the
    /// incompatible one or while connecting or connected.
    static func localOffersStart(_ state: WorkspaceStoreState, offer: ServerLoss.Reason?) -> Bool {
        switch state {
        case .unauthorized, .unreachable: offer != nil
        case .connecting, .connected, .incompatible: false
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
    ///
    /// An `offer` (the server was stopped, died again or did not start) replaces the
    /// line of an unreachable or unauthorized store with its own sentence
    /// (`ServerLoss.text`); a connected or connecting store never says it.
    static func localStatusText(_ state: WorkspaceStoreState,
                                offer: ServerLoss.Reason?) -> String? {
        switch state {
        case .connecting, .connected: return nil
        case let .incompatible(server, client):
            return "Incompatible: Wietty's core speaks version \(server) of the control channel, "
                + "and this window version \(client). Quit Wietty and open it again."
        case .unauthorized, .unreachable:
            if let offer { return ServerLoss.text(offer) }
            return statusText(state, name: "This Mac")
        }
    }
}

/// What only this Mac's own section has, beside its store: what the window keeps for
/// the section (its header and the pane's selection).
///
/// Every member is a value the section is drawn from. Built by `ContentView` each
/// time it is drawn, so a change in one of the values draws the section again.
@MainActor
struct LocalSection {
    /// The title, drawn only while there is a remote section to tell this one from,
    /// and whether the section is collapsed.
    let header: LocalSectionHeader
    /// What the pane shows, for the row and the process row a card marks.
    let selection: PaneSelection
    /// Why the section offers Start Server (`ServerRuntime.startOffer`), nil for no offer.
    let startOffer: ServerLoss.Reason?
    /// Whether a stop, a restart or a launch is under way: the button is disabled.
    let starting: Bool
    /// Start Server was pressed.
    let onStartServer: () -> Void
}

/// What a section header's group picker does, built by `ContentView` for each
/// section: both act on that section's store.
struct SectionGroupActions {
    /// Selects a group, or All for nil: `group.select` on the section's store.
    let select: (UUID?) -> Void
    /// Opens Manage groups… for the section.
    let manage: () -> Void
    /// Opens the directory browser to add a workspace to the section.
    var add: () -> Void = {}

    /// Does nothing. For a section hosted on its own, in a test.
    static var none: SectionGroupActions { SectionGroupActions(select: { _ in }, manage: {}) }
}

/// A section header's group picker: a menu labelled with the selected group, which
/// lists "All" and the section's groups with the selected one checked, and Manage
/// groups… under them. The selection is the server's, so the label changes once the
/// state answering a choice comes in, and when another client chooses.
struct SectionGroupPicker: View {
    static let manageTitle = "Manage groups…"

    let items: [WorkspaceGroupMenuItem]
    let actions: SectionGroupActions

    var body: some View {
        Menu {
            ForEach(items) { item in
                Button {
                    actions.select(item.id)
                } label: {
                    if item.isSelected {
                        Label(item.title, systemImage: "checkmark")
                    } else {
                        Text(item.title)
                    }
                }
            }
            Divider()
            Button(Self.manageTitle, action: actions.manage)
        } label: {
            Text(items.first(where: \.isSelected)?.title ?? WorkspaceGroupMenu.allTitle)
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Group")
        .accessibilityLabel("Group")
    }
}
