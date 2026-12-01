import AppKit
import SwiftUI
import WiettyCore
import WiettyShared

struct ContentView: View {
    let store: ProjectStore
    /// The MCP and LAN servers, owned by the app rather than this view. See
    /// `ServerRuntime`.
    let runtime: ServerRuntime
    /// Which local terminal the pane shows. Owned by the app. See `TerminalSelection`.
    let selection: TerminalSelection
    /// This Mac's own view of the settings: sidebar width and colours, the active
    /// group, and the notification sound. See `UIPreferences`.
    let preferences: UIPreferences
    let terminals: TerminalStack
    let remoteConnections: RemoteConnectionsStore
    /// One `WorkspaceStore` per connection. `@Observable`, as each store is, so the
    /// sidebar reads a store's state where it draws it.
    let remoteWorkspaces: WorkspaceStoresController
    let bells: BellNotifier
    /// What is covering the local terminal in the pane, and the rules that uncover
    /// it. See `PaneRouter`, which is where both live and why it is the app that owns
    /// them.
    let router: PaneRouter
    /// The prompt templates the settings page edits and the popup lists. Owned by the
    /// app, like `router`, because the popup is opened from the app menu and ⌘P.
    let promptTemplates: PromptTemplateStore
    /// Whether the prompt-template popup is up. Owned by the app for the same reason.
    let promptTemplatePresentation: PromptTemplatePresentation
    @Environment(\.openWindow) private var openWindow
    /// The app's own memory for the status bar, sampled for the window's life.
    @State private var memory = AppMemoryMonitor()
    @State private var isBusy = false
    @State private var renameTarget: (project: Project, ref: TerminalRef)?
    @State private var renameText = ""
    /// The workspace being renamed, and the name typed for it. Held here rather
    /// than on the card because the alert is the window's, not the row's.
    @State private var workspaceRenameTarget: Project?
    @State private var workspaceRenameText = ""
    /// The workspace and agent "Add Agent with args" was chosen for, and the
    /// arguments typed for it. Held here for the same reason the renames are: the
    /// dialog is the window's, not the card's.
    @State private var agentArgumentsTarget: (project: Project, agent: AgentDefinition)?
    @State private var agentArgumentsText = ""
    @State private var sections = SectionCollapseState()
    /// Counts the times "Enable config sync" was used. Whether a workspace syncs is
    /// read from disk where the local section is built, and writing the file changes
    /// nothing the section observes, so the item stayed in the card's menu until
    /// something else drew the section again. The section reads this, and the action
    /// raises it, so the section is drawn again and reads the disk right after.
    @State private var syncEnabledAt = 0
    /// The sidebar's live width while the divider is being dragged, and nil until
    /// one has been.
    ///
    /// Separate from `preferences.sidebarWidth`, which is the persisted value: a drag
    /// moves this on every frame and writes the store once, on release, so one drag
    /// is one `UserDefaults` write rather than hundreds. Nil rather than seeded,
    /// because a `@State` initial value cannot read `store` and seeding it from
    /// `.task` would lay the first frame out at the wrong width, before the hook
    /// runs. Falling back to the store on read has neither problem.
    @State private var sidebarWidth: Double?
    /// The width the current drag started from, so the gesture offsets a fixed
    /// origin instead of accumulating rounding on every frame.
    @State private var dragStartWidth: Double?
    /// Where the insertion line sits while a workspace card is being dragged over the
    /// local sidebar. Set from each drop destination's `isTargeted` closure and
    /// cleared on drop, so it moves on every frame but never writes the store: the
    /// reorder itself still happens once, in the `action` closure on release.
    @State private var dropTarget: WorkspaceDropTarget = .none
    /// Watches connected Macs for bells. Held here so its Combine subscriptions live
    /// as long as the window, and built once in `task`.
    @State private var remoteBells: RemoteBellObserver?
    /// Hands connected Macs' rows to the router, so a selected remote session follows
    /// its row through a restart. Held and built as `remoteBells` is.
    @State private var remoteRows: RemoteRowsObserver?
    /// The restarts of remote sessions asked for and not answered yet. Held here
    /// because the pane's stopped screen and the sidebar's rows both restart through
    /// one action (`remoteActions`), and a press on either holds the other.
    @State private var remoteRestarts = RemoteRestartHolds()
    /// Whether an awaited action of a connection's section is under way, per
    /// connection. Held here, and not by the section's view, because the sidebar is
    /// lazy and an action outlives a section scrolled away, and because the pane's
    /// stopped screen acts through the same section's state.
    @State private var remoteBusy = SectionBusyStates()
    /// The alert that is up, for a dismissal that names none. See `dismissAlert`.
    @State private var presentedAlert = PresentedAlert()
    /// One of the six awaited actions threw, and this is what the alert says of it.
    /// The alert is the one `store.lastError` is shown in. See `ActionAlert`.
    @State private var actionFailure: ActionAlert?

    var body: some View {
        // Not `HSplitView`. It handed the surplus to the sidebar as the window
        // grew, so widening the window widened the workspace list and left the
        // terminal pinned at its minimum, and it exposes neither a binding nor an
        // autosave name for the divider. An explicit sidebar width fixes both: the
        // sidebar is rigid, so the pane is the only flexible half and absorbs every
        // resize, and the number is ours to persist.
        GeometryReader { geometry in
            HStack(spacing: 0) {
                sidebar
                    .frame(width: SidebarWidth.clamped(desired: liveSidebarWidth.wrappedValue,
                                                       totalWidth: geometry.size.width))
                SidebarDivider(width: liveSidebarWidth,
                               dragStart: $dragStartWidth,
                               totalWidth: geometry.size.width,
                               onCommit: { preferences.sidebarWidth = $0 })
                // The bar belongs to the right column, not to the window: only the
                // divider is to its left, so the sidebar keeps the full height.
                VStack(spacing: 0) {
                    NavBarView(store: store, remoteWorkspaces: remoteWorkspaces,
                               selection: paneSelection,
                               onOpenSettings: { router.toggleSettings() })
                    Divider()
                    RightTerminalView(store: store, preferences: preferences, terminals: terminals,
                                      remoteConnections: remoteConnections,
                                      remoteWorkspaces: remoteWorkspaces,
                                      bells: bells,
                                      desktopNotifications: terminals.desktopNotifications,
                                      ghosttyColors: terminals.ghosttyColors,
                                      promptTemplates: promptTemplates,
                                      selection: paneSelection,
                                      onRestartTerminal: { restartTerminal(sessionId: $0) },
                                      onRestartRemoteTerminal: { restartRemoteTerminal($0) },
                                      remoteRestarts: remoteRestarts,
                                      remoteBusy: remoteBusy,
                                      onRestartMCPServer: { runtime.restartMCP() })
                }
                .frame(maxWidth: .infinity)
            }
        }
        // Under both halves rather than the right column, because what it reports
        // belongs to the app, not to whatever the pane shows.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StatusBarContainer(store: store, memory: memory,
                               onRestartMCPServer: { runtime.restartMCP() })
        }
        // Up under the hidden title bar, so the sidebar's buttons and the pane's bar
        // are the row the traffic lights sit in rather than a second row below an
        // empty one. See `SidebarTopBar`.
        .ignoresSafeArea(.container, edges: .top)
        // `GeometryReader` answers with whatever size it is offered and never
        // reports what its content needs, so the two halves' minimums would not
        // reach the window on their own: measured `contentMin=0.0x32.0`, and at 500
        // points the terminal ran 226 points off the right edge while the sidebar's
        // own content was squeezed under its 240. Restated here, which is the one
        // place that can still tell the window.
        .frame(minWidth: SidebarWidth.windowMinimumWidth,
               minHeight: SidebarWidth.windowMinimumHeight)
        .navigationTitle("")
        .task {
            store.startPeriodicRefresh()
            memory.start()
            // libghostty or the bundled helper failing to start is reported the same
            // way a failed terminal action is, so the message is visible on launch
            // rather than only after the first click that fails. There is nothing to
            // fall back to, so this message is all the user gets.
            if let setupError = terminals.setupError { store.lastError = setupError }
            // PTYs die with the app, so every stored
            // session id is dead. Cleared before the monitor starts, so no event
            // can arrive for an id that is about to be wiped.
            store.clearDeadSessions()
            // The selection is already wired, by `TerminalSelectionWiring` while the
            // app built its object graph. Doing it here would drop any request raised
            // before the first view appeared.
            if terminals.ghostty.ghosttyService != nil {
                // Typing into the pane answers whatever bell the terminal on screen
                // rang: its attention flag comes down on the first keystroke, so a
                // notification that arrived while Wietty was in the background clears
                // as the user starts replying, without a click on the row first.
                terminals.ghostty.onInput = { session in store.clearAttention(sessionId: session) }
            }
            startBellNotifications()
            startFollowingRemoteRows()
            terminals.monitor.start { event in store.handle(event) }
            await runtime.start(store: store, terminals: terminals)
            // Before the stores exist, so every section is drawn with its state.
            remoteBusy.keep(remoteConnections.connections.map(\.id))
            remoteWorkspaces.sync()
        }
        // A connection removed while its terminal is on screen takes the terminal
        // with it and puts the local one back. Without this the pane would sit on
        // `RightTerminalView`'s "Connection removed" placeholder with nothing in the
        // sidebar left to click out of it, since the rows went with the connection.
        // Keyed on the ids rather than the connections, so an edited name or token
        // does not count as a removal. The placeholder still earns its place: it
        // covers the frame between the store changing and this firing.
        .onChange(of: remoteConnections.connections.map(\.id)) { _, ids in
            router.connectionsChanged(to: ids)
            remoteBusy.keep(ids)
        }
        // Remembered here and not where the alert is built, so nothing is written
        // while a view is drawn.
        .onChange(of: shownAlert, initial: true) { _, shown in
            presentedAlert.alert = shown
        }
        // The same for a workspace removed while its own page is on screen: the card
        // went with it, so the page would be left with nothing in the sidebar to
        // click out of it. Keyed on the ids, so a rename is not a removal.
        .onChange(of: store.projects.map(\.id)) { _, ids in
            router.workspacesChanged(to: ids)
        }
        // A restart is held until it answers, and no longer than the selection stays:
        // a user who went away and came back finds the button live.
        .onChange(of: paneSelection) { remoteRestarts.selectionMoved() }
        .onChange(of: store.remoteEnabled) { Task { await runtime.syncRemote(store: store, terminals: terminals) } }
        .onChange(of: store.remotePort) {
            Task { await runtime.syncRemote(store: store, terminals: terminals, forceRestart: true) }
        }
        .onChange(of: store.mcpPort) { Task { await runtime.setMCPPort(store.mcpPort) } }
        .alert("Rename terminal", isPresented: renameIsPresented) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Rename") {
                if let target = renameTarget {
                    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        store.rename(target.ref, in: target.project, to: trimmed)
                    }
                }
                renameTarget = nil
            }
        }
        .alert("Rename workspace", isPresented: workspaceRenameIsPresented) {
            TextField("Name", text: $workspaceRenameText)
            Button("Cancel", role: .cancel) { workspaceRenameTarget = nil }
            Button("Rename") {
                if let target = workspaceRenameTarget {
                    store.renameWorkspace(target, to: workspaceRenameText)
                }
                workspaceRenameTarget = nil
            }
        } message: {
            Text("The folder on disk keeps its own name. Clear the field to go back "
                 + "to that name, or to the one in this workspace's wietty.json.")
        }
        .alert("Arguments for \(agentArgumentsTarget?.agent.displayName ?? "")",
               isPresented: agentArgumentsIsPresented) {
            TextField("Arguments", text: $agentArgumentsText)
            Button("Cancel", role: .cancel) { agentArgumentsTarget = nil }
            Button("Add") {
                if let target = agentArgumentsTarget {
                    openAgent(target.agent, arguments: agentArgumentsText, in: target.project)
                }
                agentArgumentsTarget = nil
            }
        } message: {
            Text("Typed after the agent's command. Clear the field to run it with no "
                 + "arguments at all.")
        }
        // The one alert for an action that failed, whichever section it was for and
        // whichever way it reported: a sentence in `store.lastError`, or an error one
        // of the awaited actions threw. See `ActionAlert`.
        .alert(
            shownAlert?.title ?? "",
            isPresented: Binding(
                get: { shownAlert != nil },
                set: { presented in if !presented { dismissAlert(presentedAlert.take()) } }
            ),
            presenting: shownAlert
        ) { alert in
            Button("OK", role: .cancel) {
                presentedAlert.alert = nil
                dismissAlert(alert)
            }
        } message: { alert in
            if let message = alert.message {
                Text(message)
            }
        }
        // A sheet rather than an alert: the commands are the whole question, an alert
        // gives a list of shell lines no room, and this is the one prompt where
        // reading before pressing is the point.
        .sheet(item: Binding(
            get: { store.pendingConfigApproval },
            set: { if $0 == nil { store.declinePendingConfig() } }
        )) { request in
            ConfigApprovalView(
                request: request,
                onRun: { store.approvePendingConfig() },
                onCancel: { store.declinePendingConfig() }
            )
        }
        // The prompt-template popup, opened by ⌘P and the app menu. Re-reads the
        // directory as it appears so a file added or edited outside the app is offered
        // without a relaunch.
        .sheet(isPresented: Binding(
            get: { promptTemplatePresentation.isPresented },
            set: { promptTemplatePresentation.isPresented = $0 }
        )) {
            PromptTemplatePickerView(
                store: promptTemplates,
                onInject: { injectTemplate($0) },
                onCancel: { promptTemplatePresentation.isPresented = false }
            )
            .onAppear { promptTemplates.reload() }
        }
    }

    /// Types a rendered template into the local terminal on screen, the write path used
    /// by MCP `send_input` and remote keystrokes (`GhosttyService.send`). No trailing
    /// newline: the cursor is left in the prompt so the text can be edited before it is
    /// sent to the agent.
    ///
    /// Gated on the terminal actually being on screen, not merely selected: the popup is
    /// reachable from the app menu while the pane shows settings, a remote session or a
    /// log, and `GhosttyService.selected` still names a local terminal underneath that
    /// cover. Typing into a terminal the user cannot see would drop the text out of
    /// sight, so this says to bring one forward rather than writing to the hidden one.
    private func injectTemplate(_ text: String) {
        promptTemplatePresentation.isPresented = false
        guard let session = paneSelection.localSession else {
            store.lastError = "Select one of this Mac's terminals first, then pick a prompt template."
            return
        }
        Task {
            do {
                try await terminals.service.send(sessionId: session, text: text)
            } catch {
                store.lastError = error.localizedDescription
            }
        }
    }

    /// What the alert shows now, or nil for no alert.
    private var shownAlert: ActionAlert? {
        .shown(lastError: store.lastError, failure: actionFailure)
    }

    /// Takes away the alert that was dismissed, and only that one: a failure waiting
    /// behind a sentence of `store.lastError` is shown next.
    ///
    /// One press of OK arrives here twice, from the button and from `isPresented`
    /// being set to false. The button names the alert it belongs to and empties
    /// `presentedAlert`, so the second arrival names none and does nothing. A
    /// dismissal with no button press (if the system makes one) names the alert that
    /// was up. Either way `ActionAlert.afterDismissing` changes nothing when it is
    /// asked twice for the same alert.
    private func dismissAlert(_ dismissed: ActionAlert?) {
        guard let dismissed else { return }
        let left = ActionAlert.afterDismissing(dismissed, lastError: store.lastError,
                                               failure: actionFailure)
        if store.lastError != left.lastError { store.lastError = left.lastError }
        if actionFailure != left.failure { actionFailure = left.failure }
    }

    /// What the pane shows and which row is marked, from the two pieces of state that
    /// live apart: the local selection in `GhosttyService`, and whatever covers it in
    /// `PaneRouter`.
    private var paneSelection: PaneSelection {
        .resolve(local: selection.current, override: router.override)
    }

    /// The width to lay out and to drag: whatever this window's drag left, or the
    /// persisted one until a drag replaces it. Reading the store here is what makes
    /// the first frame after a launch the right width.
    private var liveSidebarWidth: Binding<Double> {
        Binding(
            get: { sidebarWidth ?? preferences.sidebarWidth },
            set: { sidebarWidth = $0 }
        )
    }

    private var workspaceRenameIsPresented: Binding<Bool> {
        Binding(
            get: { workspaceRenameTarget != nil },
            set: { presented in if !presented { workspaceRenameTarget = nil } }
        )
    }

    /// Opens the rename dialog pre-filled with the name the workspace shows now, so
    /// the user edits rather than retypes, and so clearing the field is visibly the
    /// way to undo a rename.
    private func startWorkspaceRename(for project: Project) {
        workspaceRenameText = project.name
        workspaceRenameTarget = project
    }

    private var agentArgumentsIsPresented: Binding<Bool> {
        Binding(
            get: { agentArgumentsTarget != nil },
            set: { presented in if !presented { agentArgumentsTarget = nil } }
        )
    }

    private var renameIsPresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { presented in if !presented { renameTarget = nil } }
        )
    }

    /// The workspace list: the left half of the window, beside the terminal pane.
    private var sidebar: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                localSection
                ForEach(remoteConnections.connections) { connection in
                    // A store of the controller runs: the controller drops the ones it
                    // stops. A stopped store keeps the state it had, and must not be
                    // drawn.
                    if let remoteStore = remoteWorkspaces.stores[connection.id],
                       let busy = remoteBusy.state(for: connection.id) {
                        WorkspaceSectionView(
                            store: remoteStore,
                            connection: connection,
                            sections: sections,
                            actions: remoteActions(on: remoteStore, connection: connection.id, busy: busy),
                            busy: busy,
                            selectedSession: Self.selectedRemoteSession(paneSelection,
                                                                        on: connection.id),
                            onRemoveConnection: {
                                remoteConnections.remove(id: connection.id)
                                remoteWorkspaces.sync()
                            }
                        )
                    }
                }
            }
        }
        .sidebarTopBar(buttons: localSectionButtons)
        .frame(minWidth: 240)
        // The user's own sidebar colours, set once here and read by every card and
        // row under it (`EnvironmentValues.sidebarColors`). The background fills the
        // sidebar when a colour is set and is `Color.clear` otherwise, so an untouched
        // install keeps the system material.
        .foregroundStyle(preferences.sidebarColors.foreground ?? Color.primary)
        .background(preferences.sidebarColors.background ?? Color.clear)
        .environment(\.sidebarColors, preferences.sidebarColors)
        .disabled(isBusy)
        .overlay {
            if isBusy {
                ProgressView().controlSize(.small)
            }
        }
    }

    private var localSectionButtons: [SidebarSectionHeaderView.ButtonSpec] {
        Self.localSectionButtons(
            refresh: { Task { await store.refreshAllGitInfo() } },
            add: addProject)
    }

    /// The sidebar's buttons, in the window's top row (`SidebarTopBar`). They act on
    /// the local workspaces, and used to sit in the Local header.
    ///
    /// A static function taking its actions rather than a computed property, so
    /// which buttons the row shows is asserted in CI rather than only checkable
    /// by looking at the window.
    static func localSectionButtons(refresh: @escaping () -> Void,
                                    add: @escaping () -> Void)
        -> [SidebarSectionHeaderView.ButtonSpec] {
        [.init(system: "arrow.clockwise", help: "Refresh git status", action: refresh),
         .init(system: "plus", help: "Add project folder", action: add)]
    }

    /// The Local header, and whether the section under it is collapsed. Titled only
    /// while there is a remote section to tell it apart from; see `LocalSectionHeader`.
    private var localHeader: LocalSectionHeader {
        .resolve(hasRemoteConnections: !remoteConnections.connections.isEmpty,
                 storedCollapsed: sections.isCollapsed("local"))
    }

    /// The workspaces the sidebar shows: every one when no group is active, otherwise
    /// only those filed under the selected group (unassigned workspaces show only under
    /// "All"). Computed once so the last-card divider below tests against what is
    /// actually drawn. Filtering hides rows without removing anything, so a hidden
    /// workspace's terminal keeps running and the pane is left undisturbed.
    private var visibleProjects: [Project] {
        WorkspaceGroupMenu.visible(store.projects, selected: preferences.selectedGroupId)
    }

    @ViewBuilder
    private var localSection: some View {
        let header = localHeader
        let visible = visibleProjects
        // Drawn only when titled: its buttons live in `SidebarTopBar`, so an untitled
        // header would be an empty row.
        if let title = header.title {
            SidebarSectionHeaderView(
                title: title,
                collapsed: header.collapsed,
                onToggle: { sections.setCollapsed("local", !sections.isCollapsed("local")) },
                buttons: []
            )
        }
        if !header.collapsed {
            // The card draws from the control channel's models. Until task 12 the
            // local section has no `WorkspaceStore` to get them from, so they are
            // made here from the store's own values (`LocalWorkspaceExtras.workspace`),
            // one per visible project.
            let extras = LocalWorkspaceExtras(store: store)
            let actions = localActions
            // Read so that turning sync on draws this section again: see `syncEnabledAt`.
            let _ = syncEnabledAt
            ForEach(visible) { project in
                WorkspaceCardView(
                    workspace: extras.workspace(for: project),
                    collapsed: extras.isCollapsed(project.id),
                    actions: actions,
                    extras: extras,
                    // What ticks for a row is read in the row's own leaf view.
                    liveRow: extras.currentRow,
                    // The same selection the pane is drawn from, so the highlighted
                    // row and the terminal on screen cannot disagree.
                    selectedSession: paneSelection.localSession,
                    // A process row is marked while its log is in the pane, the same
                    // way a terminal row is marked while its terminal is. Only the
                    // local card: a remote card's processes are not shown here.
                    selectedProcess: Self.selectedProcess(paneSelection, in: project.id),
                    // Read from disk, so read here, each time the section is drawn.
                    syncEnabled: extras.isSyncEnabled(project.id),
                    onToggleCollapsed: { toggleCollapsed(project.id) }
                )
                // Compared on what does not tick, so a card whose own content is the
                // same is not drawn again when this section is.
                .equatable()
                .overlay(alignment: .top) {
                    WorkspaceInsertionIndicator()
                        .opacity(dropTarget.indicatesBefore(project.id) ? 1 : 0)
                }
                .draggable(project.id.uuidString)
                .dropDestination(for: String.self) { items, _ in
                    dropTarget = .none
                    guard let first = items.first, let dragged = UUID(uuidString: first) else { return false }
                    store.move(id: dragged, before: project.id)
                    return true
                } isTargeted: { targeted in
                    if targeted {
                        dropTarget = .before(project.id)
                    } else if dropTarget.indicatesBefore(project.id) {
                        dropTarget = .none
                    }
                }
                if project.id != visible.last?.id {
                    Divider()
                }
            }
            Color.clear
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
                .overlay(alignment: .top) {
                    WorkspaceInsertionIndicator()
                        .opacity(dropTarget.indicatesEnd ? 1 : 0)
                }
                .dropDestination(for: String.self) { items, _ in
                    dropTarget = .none
                    guard let first = items.first, let dragged = UUID(uuidString: first) else { return false }
                    store.moveToEnd(id: dragged)
                    return true
                } isTargeted: { targeted in
                    dropTarget = targeted ? .end : (dropTarget.indicatesEnd ? .none : dropTarget)
                }
        }
    }



    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        if panel.runModal() == .OK, let url = panel.url {
            store.addProject(url: url)
        }
    }

    // MARK: - What the cards mark

    /// The name of the process of a workspace whose log the pane is showing, or nil.
    /// A test's log and a check's are not a process row's, so they mark none.
    static func selectedProcess(_ selection: PaneSelection, in workspace: UUID) -> String? {
        guard case let .processLog(log) = selection, log.projectId == workspace,
              !log.isTest, !log.isCheck else { return nil }
        return log.name
    }

    /// The session of a connection the pane is showing, or nil. The connection is part
    /// of the question: two Macs can hand out the same session id.
    static func selectedRemoteSession(_ selection: PaneSelection, on connection: UUID) -> String? {
        guard case let .remote(session) = selection, session.connectionId == connection else { return nil }
        return session.sessionId
    }

    // MARK: - The local section's actions

    /// What the local section can do: everything.
    ///
    /// TEMPORARY in two ways, both ending with task 12, which puts the local section
    /// on a `WorkspaceStore`. The six actions of the control channel are wrappers
    /// around the `ProjectStore` calls the card made before, so they keep the sidebar
    /// busy themselves and report a failure in `store.lastError`, which the window's
    /// alert shows. And a workspace or a row is looked up in the store by its id
    /// (`project(for:)`, `store.session(withRefId:)`), which is where the model
    /// values the card hands back become the store's own again.
    private var localActions: SectionActions {
        SectionActions(
            openTerminal: { workspace in
                try await open(in: workspace) { await store.openTerminal(for: $0) }
            },
            openClaude: { workspace in
                try await open(in: workspace) { await store.openClaude(for: $0) }
            },
            activate: { row, _ in try await activate(row) },
            restart: { row, _ in try await restartTerminal(row) },
            stop: { row, _ in try await stopTerminal(row) },
            close: { row, _ in try await closeTerminal(row) },
            renameTerminal: { row, _ in startRename(row) },
            removeTerminal: { row, _ in
                guard let found = store.session(withRefId: row.id) else { return }
                store.removeTerminal(found.ref, in: found.project)
            },
            addAgent: { agent, workspace in
                guard let project = project(for: workspace) else { return }
                openAgent(agent, in: project)
            },
            addAgentWithArgs: { agent, workspace in
                guard let project = project(for: workspace) else { return }
                startAgentArguments(agent, in: project)
            },
            addWorkspace: addProject,
            editWorkspace: { router.show(.workspaceSettings($0.id)) },
            renameWorkspace: { workspace in
                guard let project = project(for: workspace) else { return }
                startWorkspaceRename(for: project)
            },
            enableConfigSync: { workspace in
                guard let project = project(for: workspace) else { return }
                store.enableConfigSync(for: project)
                syncEnabledAt += 1
            },
            removeWorkspace: { workspace in
                guard let project = project(for: workspace) else { return }
                store.remove(project)
            },
            applyConfig: { workspace in
                guard let project = project(for: workspace) else { return }
                store.applyConfigChanges(for: project)
            },
            startProcess: { process, _ in process.start() },
            stopProcess: { process, _ in process.stop() },
            restartProcess: { process, _ in process.restart() },
            killProcess: { process, _ in process.kill() },
            openProcessLog: { process, workspace in openProcessLog(process, in: workspace.id) },
            runTest: { test, workspace in
                store.testSupervisor.run(projectId: workspace.id, name: test.name)
            },
            runAllTests: { store.testSupervisor.runAll(projectId: $0.id) },
            openTestLog: { test, workspace in openTestLog(test, in: workspace.id) },
            runCheck: { check, workspace in
                store.checkSupervisor.run(projectId: workspace.id, name: check.name)
            },
            openCheckLog: { check, workspace in openCheckLog(check, in: workspace.id) }
        )
    }

    /// A tap on a card's header. By id, so the closure the card keeps holds no copy
    /// of the workspace.
    private func toggleCollapsed(_ workspace: UUID) {
        guard let project = store.projects.first(where: { $0.id == workspace }) else { return }
        store.toggleCollapsed(project)
    }

    /// The store's own value for a workspace the card names. Nil when it has been
    /// removed since the card was drawn.
    private func project(for workspace: Workspace) -> Project? {
        store.projects.first { $0.id == workspace.id }
    }

    /// Opens a row in a workspace and answers which one.
    ///
    /// The store's open answers nothing, so the new row is the one the workspace did
    /// not have before. A failed open leaves none, and has said why in
    /// `store.lastError`.
    private func open(in workspace: Workspace,
                      with opening: (Project) async -> Void) async throws -> TerminalOpenResult {
        guard let project = project(for: workspace) else { throw SectionActionFailure.gone }
        let before = Set(project.terminals.map(\.id))
        isBusy = true
        await opening(project)
        isBusy = false
        guard let opened = self.project(for: workspace)?.terminals
            .first(where: { !before.contains($0.id) }) else { throw SectionActionFailure.failed }
        return TerminalOpenResult(terminal: opened.id, session: opened.sessionId)
    }

    /// Starts a row for one of the configured agents.
    ///
    /// - Parameter arguments: what the "with args" dialog collected, or nil for the
    ///   plain menu item, which uses the agent's defaults.
    private func openAgent(_ agent: AgentDefinition, arguments: String? = nil, in project: Project) {
        Task {
            isBusy = true
            await store.openAgent(agent, arguments: arguments, for: project)
            isBusy = false
        }
    }

    /// Opens the arguments dialog pre-filled with the agent's defaults, so a user
    /// edits them rather than retyping them, and so clearing the field is visibly the
    /// way to run the agent bare.
    private func startAgentArguments(_ agent: AgentDefinition, in project: Project) {
        agentArgumentsText = agent.defaultArguments
        agentArgumentsTarget = (project, agent)
    }

    /// Opens the row's terminal if it was gone, starts its agent if it had
    /// stopped, and shows it.
    ///
    /// Selecting a session is what puts its surface in the pane, and `store.activate`
    /// does that. The override is cleared here rather than left to the selection
    /// callback because `GhosttyService.select` returns early when the session is
    /// already the selected one, and that is precisely the row a user clicks to get
    /// out of whatever is covering it: the terminal the pane was showing a moment ago.
    /// Relying on the callback alone left the click dead and, with settings on screen,
    /// left the panel with no exit at all.
    ///
    /// Before the await, so the pane switches on the click rather than after a
    /// reopen that may take a moment.
    private func activate(_ ref: TerminalRef, in project: Project) {
        router.localTerminalActivated()
        Task {
            isBusy = true
            await store.activate(ref, in: project)
            isBusy = false
        }
    }

    /// The same for a row the card names, answering the session the row has once it
    /// is started. The override is cleared before the row is looked up, so a click on
    /// a row that has just gone still uncovers the terminal, as it did.
    private func activate(_ row: TerminalRow) async throws -> String {
        router.localTerminalActivated()
        guard let found = store.session(withRefId: row.id) else { throw SectionActionFailure.gone }
        isBusy = true
        await store.activate(found.ref, in: found.project)
        isBusy = false
        return try session(of: row)
    }

    /// The session a row has now. A row with none after an action that should have
    /// given it one means the action failed, which `store.lastError` has said.
    private func session(of row: TerminalRow) throws -> String {
        guard let session = store.session(withRefId: row.id)?.ref.sessionId, !session.isEmpty else {
            throw SectionActionFailure.failed
        }
        return session
    }

    private func closeTerminal(_ row: TerminalRow) async throws {
        guard let found = store.session(withRefId: row.id) else { throw SectionActionFailure.gone }
        isBusy = true
        await store.closeTerminal(found.ref, in: found.project)
        isBusy = false
    }

    /// A row's restart button. By the session the row was drawn with, as before, and
    /// through the same guard as the pane's stopped screen.
    private func restartTerminal(_ row: TerminalRow) async throws -> String {
        guard !isBusy else { throw SectionActionFailure.busy }
        isBusy = true
        await store.restartTerminal(sessionId: row.session)
        isBusy = false
        return try session(of: row)
    }

    /// The row's restart button and the pane's stopped screen both land here, so
    /// both are covered by `isBusy`. The pane's button is the window's default, and
    /// a second Return while the first restart is still reopening would resolve the
    /// same old session twice and leave an extra shell behind.
    private func restartTerminal(sessionId: String) {
        guard !isBusy else { return }
        Task {
            isBusy = true
            await store.restartTerminal(sessionId: sessionId)
            isBusy = false
        }
    }

    /// The stopped screen's Restart for a terminal on another Mac. Refused while the
    /// sidebar is busy with a local action, as the local one is.
    ///
    /// The session is looked up in the connection's store when the button is
    /// pressed: a restart names a row, and the screen only knows its session. It
    /// then goes the way of the sidebar row's restart button (`remoteActions`), so
    /// the two hold each other and report a failure in the same alert. A session no
    /// row carries any more cannot be restarted, and the screen offers no button for
    /// one.
    private func restartRemoteTerminal(_ session: RemoteSessionRef) {
        guard !isBusy, !session.sessionId.isEmpty,
              let remoteStore = remoteWorkspaces.stores[session.connectionId],
              let busy = remoteBusy.state(for: session.connectionId) else { return }
        for workspace in remoteStore.workspaces {
            guard let row = workspace.terminals.first(where: { $0.session == session.sessionId }) else {
                continue
            }
            let restart = remoteActions(on: remoteStore, connection: session.connectionId,
                                        busy: busy).restart
            // The task belongs to nothing that can go away: the request is not
            // withdrawn by a cancel, and its end has to clear the section's busy state
            // and report a failure whatever the pane shows by then.
            Task { _ = try? await restart(row, workspace) }
            return
        }
    }

    private func stopTerminal(_ row: TerminalRow) async throws {
        guard let found = store.session(withRefId: row.id) else { throw SectionActionFailure.gone }
        isBusy = true
        await store.stopTerminal(found.ref, in: found.project)
        isBusy = false
    }

    /// Opens the rename dialog pre-filled with the row's stored name, not the name
    /// it shows: a live title is not what a rename replaces.
    private func startRename(_ row: TerminalRow) {
        guard let found = store.session(withRefId: row.id) else { return }
        renameText = found.ref.label
        renameTarget = (found.project, found.ref)
    }

    /// Puts a process's log in the pane. Deliberately reached only from "Open log"
    /// and the context menu, never from a click on the row: a process row has no
    /// activate action, so clicking one still does nothing.
    private func openProcessLog(_ process: ManagedProcess, in workspace: UUID) {
        router.show(.log(ProcessLogRef(projectId: workspace, name: process.name)))
    }

    private func openTestLog(_ test: ManagedProcess, in workspace: UUID) {
        router.show(.log(ProcessLogRef(projectId: workspace, name: test.name, isTest: true)))
    }

    private func openCheckLog(_ check: ManagedProcess, in workspace: UUID) {
        router.show(.log(ProcessLogRef(projectId: workspace, name: check.name, isCheck: true)))
    }

    // MARK: - A remote section's actions

    /// What a section of another Mac can do: the six actions of its `WorkspaceStore`,
    /// awaited one at a time per connection (`SectionBusy`), with what two of them
    /// mean for this window's pane. A thrown error is put in the window's alert.
    ///
    /// Nothing here holds a workspace or a row: the closures capture the store, the
    /// connection's id and this view's state, and are handed the row when the user
    /// acts. The card that keeps them is not built again while its compared content
    /// is the same.
    ///
    /// **Activate.** Clicking a remote row does what clicking a local one does: the
    /// serving Mac opens a session for the row when it has none, and only then does
    /// the pane attach to it, unless the user has selected something else while the
    /// answer was awaited (`RemoteActivation.shows`). The session comes from the answer rather than from the
    /// row, because a revived row gets a new one and the row still carries the dead
    /// id: attaching to that ends the pane at once. Awaited before the pane
    /// switches, unlike the local path, which never names a session.
    ///
    /// **Restart.** The answer is the row's new session. When the pane was showing
    /// the old one it shows the new one, as a local restart selects the replacement.
    /// A press is also held by session (`RemoteRestartHolds`), for the stopped
    /// screen's button, and released when the restart has answered.
    ///
    /// **Open.** The new terminal is not shown: the pane stays where it is, as it did
    /// before the actions answered. Its row appears in the card.
    ///
    /// **What is not said.** A failure the user brought about themselves raises no
    /// alert: the connection was removed or edited under the action, or Reconnect was
    /// pressed under it (`ActionAlert.reports`).
    private func remoteActions(on remoteStore: WorkspaceStore, connection: UUID,
                               busy: SectionBusy) -> SectionActions {
        // Whether the store these actions act on is still the connection's. An
        // edited connection has another store, and a removed one has none.
        let storeIsCurrent = { remoteWorkspaces.stores[connection] === remoteStore }
        var actions = SectionActions.six(on: remoteStore, busy: busy) { action, error in
            guard ActionAlert.reports(error, storeIsCurrent: storeIsCurrent(),
                                      abandoned: busy.abandoned) else { return }
            // The name the connection has when the action fails, which may not be
            // the one it had when it was started.
            let name = remoteConnections.connections.first { $0.id == connection }?.name
            if let alert = ActionAlert.failed(action, on: name ?? "the other Mac", error: error) {
                actionFailure = alert
            }
        }
        let activate = actions.activate
        actions.activate = { row, workspace in
            let before = paneSelection
            let session = try await activate(row, workspace)
            // Not when the user has put something else in the pane meanwhile, and not
            // for a connection that went while the answer was awaited.
            if RemoteActivation.shows(before: before, now: paneSelection,
                                          storeIsCurrent: storeIsCurrent()) {
                showRemote(RemoteSessionRef(connectionId: connection, sessionId: session))
            }
            return session
        }
        let restart = actions.restart
        actions.restart = { row, workspace in
            let old = RemoteSessionRef(connectionId: connection, sessionId: row.session)
            guard remoteRestarts.press(old, lastActionError: nil) else { throw SectionActionFailure.busy }
            defer { remoteRestarts.release(old) }
            let session = try await restart(row, workspace)
            router.remoteSession(old, replacedBy: session)
            return session
        }
        return actions
    }

    /// Shows a remote session in the main window's pane, the same one the local
    /// terminals use, so it arrives beside the sidebar with no second window.
    private func showRemote(_ session: RemoteSessionRef) {
        router.show(.remote(session))
    }

    // MARK: - Bells

    /// Wires bells to Notification Center: local ones from the store, remote ones
    /// from every connection's states, and a tap back to whatever shows a
    /// terminal.
    ///
    /// Called before `terminals.monitor.start`, so no bell can arrive before there is
    /// somewhere for it to go.
    private func startBellNotifications() {
        bells.onTap = { target in showBell(target) }
        // One subscription for the four things the store used to hand over as four
        // separate closures. Delivery is synchronous, so the two questions below are
        // still answered at the instant of the event rather than a turn later: an
        // event that arrived while the app was in the background must not be judged
        // against a window that has since come forward. See `StoreEventSink`.
        store.events.subscribe { event in
            switch event {
            case let .bell(project, ref):
                guard BellAlert.shouldPost(
                    appIsFrontmost: NSApp.isActive,
                    terminalIsOnScreen: paneSelection.selects(localSession: ref.sessionId)) else { return }
                let notification = BellNotification.local(workspace: project.name,
                                                          label: ref.displayName, refId: ref.id,
                                                          sound: preferences.bellSound)
                Task { await bells.post(notification) }

            // A notification the process asked for by name, with its own words. The
            // same on screen rule as a bell: a terminal the user is already looking at
            // needs no banner. The rule that differs is upstream, in the store, which
            // reports every one of these rather than only the first per flag.
            case let .notification(project, ref, title, body):
                guard BellAlert.shouldPost(
                    appIsFrontmost: NSApp.isActive,
                    terminalIsOnScreen: paneSelection.selects(localSession: ref.sessionId)) else { return }
                let notification = BellNotification.sent(workspace: project.name, label: ref.displayName,
                                                         refId: ref.id, title: title, body: body,
                                                         sound: preferences.bellSound)
                Task { await bells.post(notification) }

            // A program's status becoming something to come back for (`OSC 7501`),
            // under the setting that makes it the banner's source. The same on screen
            // rule as a bell; which transitions count, and the rate limit, are the
            // store's.
            case let .programStatus(project, ref, record):
                guard BellAlert.shouldPost(
                    appIsFrontmost: NSApp.isActive,
                    terminalIsOnScreen: paneSelection.selects(localSession: ref.sessionId)) else { return }
                let notification = BellNotification.programStatus(workspace: project.name,
                                                                  label: ref.displayName,
                                                                  refId: ref.id, record: record,
                                                                  sound: preferences.bellSound)
                Task { await bells.post(notification) }

            // Visiting a row takes its notification back, so Notification Center does
            // not keep bells that have already been dealt with.
            case let .attentionCleared(ids):
                bells.withdraw(ids.map { .local(refId: $0) })

            // Handled by the subscription in `task` that owns the pane, not here.
            case .showTerminal:
                break
            }
        }
        guard remoteBells == nil else { return }
        let observer = RemoteBellObserver { connection, diff in
            handleRemoteBells(connection: connection, diff: diff)
        }
        remoteBells = observer
        observer.start(stores: { [remoteWorkspaces] in remoteWorkspaces.stores })
    }

    /// Starts handing every connection's rows to the router. Idempotent, as the bells'
    /// observer is, because `task` can run again for the same window.
    private func startFollowingRemoteRows() {
        guard remoteRows == nil else { return }
        let observer = RemoteRowsObserver { connection, rows in
            router.remoteRowsChanged(on: connection, to: rows)
        }
        remoteRows = observer
        observer.start(stores: { [remoteWorkspaces] in remoteWorkspaces.stores })
    }

    private func handleRemoteBells(connection: UUID, diff: RemoteBellDiff) {
        // The connection's own name, because a bell says nothing useful without which
        // Mac it came from. Falls back rather than dropping the notification: a
        // connection being renamed at that instant is not a reason to stay silent.
        let name = remoteConnections.connections.first { $0.id == connection }?.name ?? "Remote"
        for ringer in diff.ringing {
            let session = RemoteSessionRef(connectionId: connection, sessionId: ringer.sessionId)
            guard BellAlert.shouldPost(
                appIsFrontmost: NSApp.isActive,
                terminalIsOnScreen: paneSelection.selects(remoteSession: ringer.sessionId,
                                                         on: connection)) else { continue }
            let notification = BellNotification.remote(connection: name, workspace: ringer.workspace,
                                                       label: ringer.label, session: session,
                                                       sound: preferences.bellSound)
            Task { await bells.post(notification) }
        }
        bells.withdraw(diff.cleared.map {
            .remote(RemoteSessionRef(connectionId: connection, sessionId: $0))
        })
    }

    /// A tapped notification, which does exactly what clicking the row does, after
    /// bringing the window it lives in forward.
    ///
    /// `openWindow` rather than reaching into `NSApp.windows`, because it focuses the
    /// window whether or not this process was already running: a tapped notification
    /// can relaunch a quit app, and the scene is then restored rather than found.
    ///
    /// It does not exist to reopen a window closed while the app runs. That cannot
    /// happen: there is one `Window` scene and no app delegate, so closing it quits
    /// the app, which was established by experiment during issue #84.
    private func showBell(_ target: BellTarget) {
        openWindow(id: WiettyApp.mainWindowID)
        NSApp.activate()
        switch target {
        case .local(let refId):
            // Gone in the meantime: a notification outlives the row it is about, and a
            // removed row has nothing to show.
            guard let found = store.session(withRefId: refId) else { return }
            activate(found.ref, in: found.project)
        case .remote(let session):
            // The same rule as the local case, on the connection rather than the row:
            // a notification outlives the connection it came from, and one that has
            // been removed has no session left to show.
            guard remoteWorkspaces.stores[session.connectionId] != nil else { return }
            showRemote(session)
        }
    }
}
