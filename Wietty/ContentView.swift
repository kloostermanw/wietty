import AppKit
import SwiftUI
import WiettyCore
import WiettyShared

struct ContentView: View {
    let store: ProjectStore
    /// The MCP and LAN servers, owned by the app rather than this view. See
    /// `ServerRuntime`.
    let runtime: ServerRuntime
    /// Which row of this Mac the pane shows, and the session it has. Owned by the
    /// app. See `TerminalSelection`.
    let selection: TerminalSelection
    /// This Mac's own view of the settings: sidebar width and colours, the active
    /// group, and the notification sound. See `UIPreferences`.
    let preferences: UIPreferences
    let terminals: TerminalStack
    let remoteConnections: RemoteConnectionsStore
    /// One `WorkspaceStore` per connection. `@Observable`, as each store is, so the
    /// sidebar reads a store's state where it draws it.
    let remoteWorkspaces: WorkspaceStoresController
    /// This Mac's own workspaces, as its core serves them on the control channel's
    /// Unix socket. The local section is drawn from it, and the actions the channel
    /// has a method for are made on it. Owned by the app, and started here once the
    /// core's server listens.
    let localWorkspaces: WorkspaceStore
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
    /// The row "Rename" was chosen for, with the section it belongs to, so the dialog
    /// calls that section's `rename`. Held here because the dialog is the window's.
    @State private var renameTarget: (source: SectionSource, row: TerminalRow, workspace: Workspace)?
    @State private var renameText = ""
    /// The workspace being renamed, and the name typed for it. Held here rather
    /// than on the card because the alert is the window's, not the row's.
    @State private var workspaceRenameTarget: Project?
    @State private var workspaceRenameText = ""
    /// The section, workspace and agent "Add Agent with args" was chosen for, and the
    /// arguments typed for it. Held here for the same reason the renames are: the
    /// dialog is the window's, not the card's.
    @State private var agentArgumentsTarget: (source: SectionSource, agent: Agent, workspace: Workspace)?
    @State private var agentArgumentsText = ""
    @State private var sections = SectionCollapseState()
    /// Counts the times "Enable config sync" was used. Whether a workspace syncs is
    /// read from disk where the local section is built, and writing the file changes
    /// nothing the section observes, so the item stayed in the card's menu until
    /// something else drew the section again. The section is handed this, and the
    /// action raises it, so the section is drawn again and reads the disk right after.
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
    /// Whether an awaited action of a connection's section is under way, per
    /// connection. Held here, and not by the section's view, because the sidebar is
    /// lazy and an action outlives a section scrolled away, and because the pane's
    /// stopped screen acts through the same section's state.
    @State private var remoteBusy = SectionBusyStates()
    /// The same for the local section. While it is busy the whole sidebar is
    /// disabled, as it is for a local action that has no method yet (`isBusy`).
    @State private var localBusy = SectionBusy()
    /// The alert that is up, for a dismissal that names none. See `dismissAlert`.
    @State private var presentedAlert = PresentedAlert()
    /// One of the awaited requests threw, and this is what the alert says of it.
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
                                      localSession: selection.current,
                                      localWorkspaces: localWorkspaces,
                                      localActingOn: localBusy.actingOn,
                                      onRestartRow: { restartRow($0) },
                                      remoteBusy: remoteBusy,
                                      onRemoteRowGone: { router.rowGone($0, replacement: $1) },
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
            terminals.monitor.start { event in store.handle(event) }
            // The local section's store is started as soon as the core's control
            // server listens, and before the other servers are awaited, so the
            // sidebar fills without waiting for a port to be bound.
            await runtime.start(store: store, terminals: terminals,
                                whenControlIsUp: { localWorkspaces.start() })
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
                        rename(target, to: trimmed)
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
        .alert("Arguments for \(agentArgumentsTarget?.agent.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")",
               isPresented: agentArgumentsIsPresented) {
            TextField("Arguments", text: $agentArgumentsText)
            Button("Cancel", role: .cancel) { agentArgumentsTarget = nil }
            Button("Add") {
                if let target = agentArgumentsTarget {
                    openAgent(target, arguments: agentArgumentsText)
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

    /// Types a rendered template into the row the pane shows, of this Mac or of
    /// another, through its section's `sendText` (`terminal.send` on the channel).
    /// The template files are this Mac's own and only the rendered text crosses the
    /// wire. No trailing newline: the cursor is left in the prompt so the text can be
    /// edited before it is sent to the agent.
    ///
    /// The target is the row on screen (`TemplateTarget`), not merely the one
    /// selected: the popup is reachable from the app menu while the pane shows
    /// settings or a log, and `TerminalSelection` still names a local row underneath
    /// that cover. Typing into a terminal the user cannot see would drop the text out
    /// of sight, so this says to bring one forward instead.
    ///
    /// A failure is shown by the section's own alert (`ActionAlert`). A busy section
    /// is waited for, not refused (`SectionActions.requests`).
    private func injectTemplate(_ text: String) {
        promptTemplatePresentation.isPresented = false
        guard let address = TemplateTarget.row(in: paneSelection),
              let actions = sectionActions(for: address.source),
              let found = SelectedRow.find(address.terminal, in: workspaces(of: address.source)) else {
            store.lastError = "Select a terminal first, then pick a prompt template."
            return
        }
        Task { try? await actions.sendText(found.row, found.workspace, text) }
    }

    /// The workspaces a section's state carries.
    private func workspaces(of source: SectionSource) -> [Workspace] {
        switch source {
        case .local: return localWorkspaces.workspaces
        case .connection(let id): return remoteWorkspaces.stores[id]?.workspaces ?? []
        }
    }

    /// A section's actions, or nil for a connection that has none any more.
    private func sectionActions(for source: SectionSource) -> SectionActions? {
        switch source {
        case .local:
            return localActions()
        case .connection(let id):
            guard let remoteStore = remoteWorkspaces.stores[id],
                  let busy = remoteBusy.state(for: id) else { return nil }
            return remoteActions(on: remoteStore, connection: id, busy: busy)
        }
    }

    /// Sets the window's two dialogs on a section's actions, for every section.
    private func withDialogs(_ actions: SectionActions, in source: SectionSource) -> SectionActions {
        var actions = actions
        actions.askRename = { row, workspace in
            renameText = row.label
            renameTarget = (source, row, workspace)
        }
        actions.askAgentArguments = { agent, workspace in
            agentArgumentsText = agent.defaultArguments
            agentArgumentsTarget = (source, agent, workspace)
        }
        return actions
    }

    /// Renames the row the dialog was opened for, through its section. A failure is
    /// said by the section's alert.
    private func rename(_ target: (source: SectionSource, row: TerminalRow, workspace: Workspace),
                        to name: String) {
        guard let actions = sectionActions(for: target.source) else { return }
        Task { try? await actions.rename(target.row, target.workspace, name) }
    }

    /// Starts the agent the dialog was opened for, with the arguments typed.
    private func openAgent(_ target: (source: SectionSource, agent: Agent, workspace: Workspace),
                           arguments: String) {
        guard let actions = sectionActions(for: target.source) else { return }
        Task { _ = try? await actions.openAgent(target.agent, arguments, target.workspace) }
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
    /// live apart: the selected row of this Mac in `TerminalSelection`, and whatever
    /// covers it in `PaneRouter`.
    private var paneSelection: PaneSelection {
        .resolve(local: selection.row, override: router.override)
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
                            selectedRow: paneSelection.row(in: .connection(connection.id)),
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
        .disabled(sidebarIsBusy)
        .overlay {
            if sidebarIsBusy {
                ProgressView().controlSize(.small)
            }
        }
    }

    /// A local action is under way. The whole sidebar waits for it, the sections of
    /// other Macs too, as it always did for a local action.
    private var sidebarIsBusy: Bool {
        localBusy.isBusy
    }

    private var localSectionButtons: [SidebarSectionHeaderView.ButtonSpec] {
        Self.localSectionButtons(
            refresh: refreshGit,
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
                 storedCollapsed: sections.isCollapsed(WorkspaceSectionView.localKey))
    }

    /// This Mac's own section: a `WorkspaceSectionView` on the store of its own
    /// core, as a section of another Mac is one on that Mac's store. What the
    /// channel does not carry reaches it beside the store (`LocalSection`).
    ///
    /// The group filter hides rows without removing anything, so a hidden
    /// workspace's terminal keeps running and the pane is left undisturbed.
    private var localSection: some View {
        WorkspaceSectionView(
            store: localWorkspaces,
            local: LocalSection(
                header: localHeader,
                extras: LocalWorkspaceExtras(store: store),
                visible: WorkspaceGroupMenu.visibleIds(store.projects,
                                                       selected: preferences.selectedGroupId),
                selection: paneSelection,
                syncEnabledAt: syncEnabledAt,
                dropTarget: $dropTarget,
                onToggleCollapsed: { toggleCollapsed($0) },
                onMove: { dragged, before in
                    if let before {
                        store.move(id: dragged, before: before)
                    } else {
                        store.moveToEnd(id: dragged)
                    }
                }),
            sections: sections,
            actions: localActions(),
            busy: localBusy)
    }

    /// The top bar's refresh button: `git.refresh` on the local store, so through
    /// the channel as a card's actions are. The core starts the refresh and answers
    /// at once, and the cards change as the states come in. Not one of the section's
    /// awaited actions: nothing is busy while the refresh runs, as nothing was
    /// before. A request that fails (no connection) goes into the window's alert.
    private func refreshGit() {
        Task {
            do {
                try await localWorkspaces.refreshGit()
            } catch {
                if let alert = ActionAlert.failed(.refreshGit, on: nil, error: error) {
                    actionFailure = alert
                }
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

    // MARK: - The local section's actions

    /// What the local section can do: everything.
    ///
    /// The nine requests of the control channel are requests on the local store, as a
    /// remote section's are on its own (`SectionActions.local`): awaited one at a time,
    /// with the sidebar busy meanwhile, and a thrown `ControlError` put in the
    /// window's alert. `ProjectStore` is not called for them, and `store.lastError`
    /// is not where they report.
    ///
    /// What they mean for the pane is this window's to carry out, since the channel
    /// shows nothing on the Mac that serves, and it is what they mean in a section of
    /// another Mac (`SectionActions.selecting`, see `remoteActions`): a tap selects
    /// the row, an open selects the row its answer names, and a restart needs
    /// nothing, because the selection names the row and follows its session. The
    /// row selected is this Mac's, so it becomes the local selection and takes away
    /// what covers the terminal (`PaneRouter.show(_:local:)`).
    ///
    /// A failure is always said: nothing the user does here ends the local store.
    /// The one exception is `reports`, for an activation nobody clicked a card for.
    ///
    /// Every other action has no method yet and still calls `ProjectStore`, looking
    /// its workspace up there by id (`project(for:)`). Those report in
    /// `store.lastError`.
    ///
    /// - Parameter reports: whether a failure of one of the requests is put in the alert.
    private func localActions(reports: @escaping @MainActor (any Error) -> Bool = { _ in true })
        -> SectionActions {
        var actions = withDialogs(SectionActions.local(
            on: localWorkspaces, busy: localBusy,
            failed: { action, error in
                guard reports(error) else { return }
                if let alert = ActionAlert.failed(action, on: nil, error: error) {
                    actionFailure = alert
                }
            },
            selection: { paneSelection },
            show: { router.show($0, local: selection) }), in: .local)
        actions.addWorkspace = addProject
        actions.editWorkspace = { router.show(.workspaceSettings($0.id)) }
        actions.renameWorkspace = { workspace in
            guard let project = project(for: workspace) else { return }
            startWorkspaceRename(for: project)
        }
        actions.enableConfigSync = { workspace in
            guard let project = project(for: workspace) else { return }
            store.enableConfigSync(for: project)
            syncEnabledAt += 1
        }
        actions.removeWorkspace = { workspace in
            guard let project = project(for: workspace) else { return }
            store.remove(project)
        }
        actions.applyConfig = { workspace in
            guard let project = project(for: workspace) else { return }
            store.applyConfigChanges(for: project)
        }
        actions.startProcess = { process, _ in process.start() }
        actions.stopProcess = { process, _ in process.stop() }
        actions.restartProcess = { process, _ in process.restart() }
        actions.killProcess = { process, _ in process.kill() }
        actions.openProcessLog = { process, workspace in openProcessLog(process, in: workspace.id) }
        actions.runTest = { test, workspace in
            store.testSupervisor.run(projectId: workspace.id, name: test.name)
        }
        actions.runAllTests = { store.testSupervisor.runAll(projectId: $0.id) }
        actions.openTestLog = { test, workspace in openTestLog(test, in: workspace.id) }
        actions.runCheck = { check, workspace in
            store.checkSupervisor.run(projectId: workspace.id, name: check.name)
        }
        actions.openCheckLog = { check, workspace in openCheckLog(check, in: workspace.id) }
        return actions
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

    /// The stopped screen's Restart, for the row the pane shows: of this Mac or of
    /// another. Refused while the sidebar is busy with a local action.
    ///
    /// The row is looked up in its section's store when the button is pressed, so
    /// the restart is handed the live row, and it then goes the way of the sidebar
    /// row's restart button (`localActions`, `remoteActions`): awaited, with the
    /// section busy until it answers, and a failure in the window's alert. That busy
    /// state is what refuses a second press, here and in the sidebar, since both act
    /// through one `SectionBusy`: the button is the window's default, and a second
    /// Return while the first restart is still reopening would otherwise restart the
    /// row twice.
    ///
    /// Nothing is done to the pane. It shows the row, and follows the session the
    /// row gets.
    ///
    /// A row of another Mac that no state carries any more cannot be restarted, and
    /// its screen offers no button. A row of this Mac that the local store's state
    /// lacks (the store is not connected) is said, not passed over: the button was
    /// pressed.
    private func restartRow(_ address: RowAddress) {
        guard !sidebarIsBusy else { return }
        let restart: (TerminalRow, Workspace) async throws -> String
        let found: (row: TerminalRow, workspace: Workspace)
        switch address.source {
        case .local:
            guard let row = SelectedRow.find(address.terminal, in: localWorkspaces.workspaces) else {
                actionFailure = ActionAlert.failed(.restart, on: nil, error: LocalRows.noRow)
                return
            }
            found = row
            restart = localActions().restart
        case .connection(let connection):
            guard let remoteStore = remoteWorkspaces.stores[connection],
                  let busy = remoteBusy.state(for: connection),
                  let row = SelectedRow.find(address.terminal, in: remoteStore.workspaces) else { return }
            found = row
            restart = remoteActions(on: remoteStore, connection: connection, busy: busy).restart
        }
        // The task belongs to nothing that can go away: the request is not withdrawn
        // by a cancel, and its end has to clear the section's busy state and report a
        // failure whatever the pane shows by then.
        Task { _ = try? await restart(found.row, found.workspace) }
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

    /// What a section of another Mac can do: the nine requests of its `WorkspaceStore`,
    /// awaited one at a time per connection (`SectionBusy`), with what three of them
    /// mean for this window's pane. A thrown error is put in the window's alert.
    ///
    /// Nothing here holds a workspace or a row: the closures capture the store, the
    /// connection's id and this view's state, and are handed the row when the user
    /// acts. The card that keeps them is not built again while its compared content
    /// is the same.
    ///
    /// **Activate.** A tap selects the row, and what is selected is the row, not a
    /// session (`RowAddress`). A row with a running session is put in the pane at
    /// once, and `activate` is sent after it: its answer is not needed to show the
    /// row. Any other row has nothing to show yet, so `activate` is awaited first, and
    /// the row is selected when it has answered, unless the user has selected
    /// something else meanwhile (`RemoteActivation.shows`). Which of the two is
    /// `RowTap.rule`, and both are carried out by `SectionActions.selecting`. A failure
    /// raises the alert either way.
    ///
    /// **Open.** The row the answer names is selected, under the same rule: not when
    /// the user has put something else in the pane while the open was awaited.
    ///
    /// **Restart.** Nothing for the pane to do. The selection names the row, the row
    /// keeps its id, and the pane shows whichever session the row has
    /// (`RemoteRowPane`), so a restart by anyone is followed by the state that
    /// carries the new session.
    ///
    /// **What is not said.** A failure the user brought about themselves raises no
    /// alert: the connection was removed or edited under the action, or Reconnect was
    /// pressed under it (`ActionAlert.reports`).
    private func remoteActions(on remoteStore: WorkspaceStore, connection: UUID,
                               busy: SectionBusy) -> SectionActions {
        // Whether the store these actions act on is still the connection's. An
        // edited connection has another store, and a removed one has none.
        let storeIsCurrent = { remoteWorkspaces.stores[connection] === remoteStore }
        let actions = SectionActions.requests(on: remoteStore, busy: busy) { action, error in
            guard ActionAlert.reports(error, storeIsCurrent: storeIsCurrent(),
                                      abandoned: busy.abandoned) else { return }
            // The name the connection has when the action fails, which may not be
            // the one it had when it was started.
            let name = remoteConnections.connections.first { $0.id == connection }?.name
            if let alert = ActionAlert.failed(action, on: name ?? "the other Mac", error: error) {
                actionFailure = alert
            }
        }
        return withDialogs(actions.selecting(in: .connection(connection),
                                             isBusy: { busy.isBusy },
                                             selection: { paneSelection },
                                             storeIsCurrent: { storeIsCurrent() },
                                             show: { router.show($0, local: selection) }),
                           in: .connection(connection))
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
                    terminalIsOnScreen: paneSelection.selects(.local(ref.id))) else { return }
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
                    terminalIsOnScreen: paneSelection.selects(.local(ref.id))) else { return }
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
                    terminalIsOnScreen: paneSelection.selects(.local(ref.id))) else { return }
                let notification = BellNotification.programStatus(workspace: project.name,
                                                                  label: ref.displayName,
                                                                  refId: ref.id, record: record,
                                                                  sound: preferences.bellSound)
                Task { await bells.post(notification) }

            // Visiting a row takes its notification back, so Notification Center does
            // not keep bells that have already been dealt with.
            case let .attentionCleared(ids):
                bells.withdraw(ids.map { .local(refId: $0) })

            // Handled by the subscription that owns the selection
            // (`TerminalSelectionWiring`), not here.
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

    private func handleRemoteBells(connection: UUID, diff: RemoteBellDiff) {
        // The connection's own name, because a bell says nothing useful without which
        // Mac it came from. Falls back rather than dropping the notification: a
        // connection being renamed at that instant is not a reason to stay silent.
        let name = remoteConnections.connections.first { $0.id == connection }?.name ?? "Remote"
        for ringer in diff.ringing {
            let row = RowAddress(source: .connection(connection), terminal: ringer.terminal)
            guard BellAlert.shouldPost(
                appIsFrontmost: NSApp.isActive,
                terminalIsOnScreen: paneSelection.selects(row)) else { continue }
            let notification = BellNotification.remote(connection: name, workspace: ringer.workspace,
                                                       label: ringer.label, row: row,
                                                       sound: preferences.bellSound)
            Task { await bells.post(notification) }
        }
        bells.withdraw(diff.cleared.map { .remote(connection: connection, terminal: $0) })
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
        let row = target.row
        switch row.source {
        case .local:
            // What a click on the row does, so through the channel, by the rule a
            // click has (`RowTap`): a row with a running session is selected at once,
            // any other when its activation has answered.
            //
            // A tap that comes while another local action is awaited waits for that
            // one to end. A tap always activated its row, and one made at a bad
            // moment must not be lost: the banner is gone once it was tapped. The
            // row is looked up after the wait, as it is by then: a notification
            // outlives the row it is about, also a row the awaited action closed,
            // and a row that is gone is nothing to activate and nothing to report
            // (`BellTap.local`, `BellTap.reports`).
            //
            // Nothing suspends between the wait and the activation's own claim of the
            // section, so two taps that waited are sent one after the other.
            let activate = localActions(reports: BellTap.reports).activate
            Task {
                await localBusy.whenIdle()
                let known = store.session(withRefId: row.terminal).map {
                    (workspace: $0.project.id, name: $0.project.name)
                }
                guard let found = BellTap.local(row.terminal, known: known,
                                                workspaces: localWorkspaces.workspaces) else { return }
                _ = try? await activate(found.row, found.workspace)
            }
        case .connection(let connection):
            // The same rule: a notification outlives the row it is about and the
            // connection it came from, and a row that is in no state of its
            // connection has nothing to show. A row that is there is selected,
            // whatever session it has by now.
            guard let shown = BellTap.selection(
                for: row, workspaces: remoteWorkspaces.stores[connection]?.workspaces)
            else { return }
            router.show(shown, local: selection)
        }
    }
}
