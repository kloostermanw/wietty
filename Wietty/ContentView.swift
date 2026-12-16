import AppKit
import SwiftUI
import WiettyCore
import WiettyShared

struct ContentView: View {
    /// What finds this Mac's server or launches it, owned by the app rather than this
    /// view. This view starts it and shows its `failure`. See `ServerRuntime`.
    let runtime: ServerRuntime
    /// Which row of this Mac the pane shows, and the session it has. Owned by the
    /// app. See `TerminalSelection`.
    let selection: TerminalSelection
    /// This Mac's own view of the settings: sidebar width and colours and the
    /// notification sound. See `UIPreferences`.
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
    /// The local section's management requests, and the message of the last that
    /// failed, which the section shows. Owned by the app because the app menu's
    /// Group submenu selects on the local store too (`GroupCommand`).
    let localRequests: SectionRequests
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
    /// The workspace being renamed, with the section it belongs to, and the name
    /// typed for it. Held here rather than on the card because the alert is the
    /// window's, not the row's.
    @State private var workspaceRenameTarget: (source: SectionSource, workspace: UUID)?
    @State private var workspaceRenameText = ""
    /// The workspace Remove was chosen for, and what the confirmation says of it.
    @State private var workspaceRemoval: WorkspaceRemoval?
    /// The workspace New group… was chosen for, with its section, and the name typed
    /// for the group.
    @State private var newGroupTarget: (source: SectionSource, workspace: UUID)?
    @State private var newGroupText = ""
    /// The section, workspace and agent "Add Agent with args" was chosen for, and the
    /// arguments typed for it. Held here for the same reason the renames are: the
    /// dialog is the window's, not the card's.
    @State private var agentArgumentsTarget: (source: SectionSource, agent: Agent, workspace: Workspace)?
    @State private var agentArgumentsText = ""
    @State private var sections = SectionCollapseState()
    /// The sidebar's live width while the divider is being dragged, and nil until
    /// one has been.
    ///
    /// Separate from `preferences.sidebarWidth`, which is the persisted value: a drag
    /// moves this on every frame and writes the preference once, on release, so one
    /// drag is one `UserDefaults` write rather than hundreds. Nil rather than seeded,
    /// because a `@State` initial value cannot read `preferences` and seeding it from
    /// `.task` would lay the first frame out at the wrong width, before the hook
    /// runs. Falling back to `preferences.sidebarWidth` on read has neither problem.
    @State private var sidebarWidth: Double?
    /// The width the current drag started from, so the gesture offsets a fixed
    /// origin instead of accumulating rounding on every frame.
    @State private var dragStartWidth: Double?
    /// Reads the events of every section's store: banners, their withdrawal, and
    /// MCP's request to show a row of this Mac. Held here so its readers live as long
    /// as the window, and built once in `task`. See `ControlEventRouter`.
    @State private var eventRouter: ControlEventRouter?
    /// Whether an awaited action of a connection's section is under way, per
    /// connection. Held here, and not by the section's view, because the sidebar is
    /// lazy and an action outlives a section scrolled away, and because the pane's
    /// stopped screen acts through the same section's state.
    @State private var remoteBusy = SectionBusyStates()
    /// The same for the local section. While it is busy the whole sidebar is
    /// disabled.
    @State private var localBusy = SectionBusy()
    /// The management requests of each connection's section, and the message of the
    /// last that failed, which the section shows. Held here for the reason
    /// `remoteBusy` is.
    @State private var remoteRequests = SectionRequestsStates()
    /// The groups sheet that is up, for the section whose header opened it.
    @State private var manageGroups: ManageGroupsPresentation?
    /// The directory browser that is up, for the section that opened it.
    @State private var directoryBrowser: DirectoryBrowserPresentation?
    /// The workspace whose `wietty.json` lines the approval sheet asks about, if it is
    /// asked. Set by a card's Allow… marker, and by an add whose answer needs approval
    /// (`approvalAfterBrowser`); nothing else sets it, not at launch either.
    @State private var approvalAsked: WorkspaceAddress?
    /// What the browser sheet's Add answered, kept until that sheet is gone so that the
    /// two sheets never overlap (`ConfigApproval.askedAfterAdd`).
    @State private var approvalAfterBrowser: WorkspaceAddress?
    /// The alert that is up, for a dismissal that names none. See `dismissAlert`.
    @State private var presentedAlert = PresentedAlert()
    /// One of the awaited requests threw, and this is what the alert says of it.
    /// The alert is the one the window's own sentence and the server's notices are
    /// shown in. See `ActionAlert`.
    @State private var actionFailure: ActionAlert?
    /// The window's own sentence and question for the alert (`WindowNotice`). Owned by
    /// the app, because the app menu's Quit and Stop Server says a refusal in it.
    let windowNotice: WindowNotice
    /// The server builds Keep was pressed for, asked about no more until the app quits.
    /// In memory only (`ServerMismatch.asks`).
    @State private var keptBuilds: Set<String> = []
    /// The local store's notices this window has dismissed, kept until the state no
    /// longer lists them (`ActionAlert.pruned`).
    @State private var dismissedNotices: Set<UUID> = []
    /// The server setup error already said, so a reconnect does not say it again.
    @State private var saidServerSetupError: String?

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
                    NavBarView(remoteWorkspaces: remoteWorkspaces,
                               selection: paneSelection,
                               localWorkspaces: localWorkspaces,
                               onOpenSettings: { router.toggleSettings() })
                    Divider()
                    RightTerminalView(preferences: preferences, terminals: terminals,
                                      remoteConnections: remoteConnections,
                                      remoteWorkspaces: remoteWorkspaces,
                                      bells: bells,
                                      desktopNotifications: terminals.desktopNotifications,
                                      ghosttyColors: terminals.ghosttyColors,
                                      promptTemplates: promptTemplates,
                                      selection: paneSelection,
                                      localWorkspaces: localWorkspaces,
                                      localBusy: localBusy,
                                      onRestartRow: { restartRow($0) },
                                      remoteBusy: remoteBusy,
                                      onRemoteRowGone: { router.rowGone($0, replacement: $1) },
                                      workspaceManagement: { management(for: $0) },
                                      logOpens: router.logOpens)
                }
                .frame(maxWidth: .infinity)
            }
        }
        // Under both halves rather than the right column, because what it reports
        // belongs to the app, not to whatever the pane shows.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StatusBarContainer(local: localWorkspaces, requests: localRequests, memory: memory)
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
            // The window's own steps come first, before `runtime.start` waits for the
            // server: none of them waits for it.
            memory.start()
            // libghostty or the bundled helper failing to start is reported the same
            // way a failed terminal action is, so the message is visible on launch
            // rather than only after the first click that fails. There is nothing to
            // fall back to, so this message is all the user gets. The window's own
            // settings file that could not be read is said with it, not under it. A
            // server that did not come up is not known yet (`runtime.start` waits for
            // it), nor is the server's own setup error (it arrives over the control
            // channel): the `onChange`s below say each when it is.
            if let sentence = WindowNotice.atLaunch(setupError: terminals.setupError,
                                                    settingsFailure: preferences.failure) {
                windowNotice.sentence = sentence
            }
            // The selection is already wired, by `TerminalSelectionWiring` while the
            // app built its object graph. A `show_terminal` raised before the first
            // view appeared waits in the local store's events until they are read.
            wireTypedKeys()
            wirePaneCloses()
            startEvents()
            // Finds this Mac's server or launches it and waits for its control socket
            // (nothing under a test host). The local section's store is started once
            // the wait is over, also when no server came up: the section then says it
            // is unreachable.
            await runtime.start(panes: terminals.panes, whenControlIsUp: { localWorkspaces.start() })
            // Before the stores exist, so every section is drawn with its state.
            remoteBusy.keep(remoteConnections.connections.map(\.id))
            remoteRequests.keep(remoteConnections.connections.map(\.id))
            remoteWorkspaces.sync()
            followRemoteEvents()
        }
        // A server answers after all (one that came up after the wait gave up): the
        // stored failure goes. An alert still up is left as it is. The store dropping
        // from connected is a lost server: one that died is launched again, and a stop
        // or a second death is offered in the section.
        .onChange(of: localWorkspaces.state == .connected) { was, connected in
            if connected { runtime.serverAnswered() } else if was { serverLost() }
        }
        // No server came up (`runtime.failure`), known once `runtime.start` has waited,
        // after the launch's sentence. A sentence still shown is kept
        // (`WindowNotice.serverFailed`).
        .onChange(of: runtime.failure) { _, failure in
            windowNotice.serverFailed(failure)
        }
        // A save of the window's own settings failed (`UIPreferences.failure`). Once
        // per run of failures, because this fires only when the value changes: a save
        // that succeeds clears it, and the next failure shows again. The launch's
        // failure is the `.task`'s.
        .onChange(of: preferences.failure) { _, failure in
            windowNotice.settingsFailed(failure)
        }
        // The server's setup error (its stream socket could not be bound) arrives with
        // the local store's `settings`, after the launch's sentence was made. Said once
        // when it arrives, as a setup error was at launch, and only when it is what
        // `terminals.setupError` says: the window's own failure, said at launch, wins.
        // A sentence still shown is kept (`WindowNotice.serverSetupErrorArrived`).
        // Decided by `ServerSetupErrorStep`: keyed on the error only while the store is
        // connected (`terminals.setupError` reads nothing of a server that is gone), and
        // said once per error, so a reconnect to a server with the same error says nothing.
        .onChange(of: seenServerSetupError) { _, seen in
            let step = ServerSetupErrorStep.step(seen, stackError: terminals.setupError,
                                                 said: saidServerSetupError)
            saidServerSetupError = step.said
            if let say = step.say { windowNotice.serverSetupErrorArrived(say) }
        }
        // A server from another build: asked once the store is connected, when its
        // `settings` (sent before `workspaces`) and its rows are both in, so the sentence
        // counts the terminals a restart closes. Asked again on every connection to a
        // build that is neither this window's nor kept; a question about another build is
        // taken back (`ServerMismatch.step`).
        .onChange(of: connectedServerBuild) { _, build in
            switch ServerMismatch.step(server: build, own: BuildIdentity.current, kept: keptBuilds,
                                       shown: windowNotice.choice,
                                       terminals: ServerMismatch.openTerminals(in: localWorkspaces.workspaces)) {
            case .ask(let choice): windowNotice.choice = choice
            case .takeBack: windowNotice.choice = nil
            case .nothing: break
            }
        }
        // Every connection's store is read for its events, and the reader of a store
        // that went or was replaced (an edited connection gets a new one) is ended.
        // Keyed on the store objects, so a new state of a store is no change here.
        .onChange(of: remoteWorkspaces.stores.mapValues(ObjectIdentifier.init)) {
            followRemoteEvents()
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
            remoteRequests.keep(ids)
        }
        // Remembered here and not where the alert is built, so nothing is written
        // while a view is drawn.
        .onChange(of: shownAlert, initial: true) { _, shown in
            presentedAlert.show(shown)
        }
        // A dismissed notice the state no longer lists is forgotten, so the set
        // does not grow.
        .onChange(of: localWorkspaces.notices) { _, notices in
            let kept = ActionAlert.pruned(dismissedNotices, to: notices)
            if kept != dismissedNotices { dismissedNotices = kept }
        }
        // The same for a workspace removed while its own page is on screen: the card
        // went with it, so the page would be left with nothing in the sidebar to
        // click out of it. Keyed on the ids, so a rename is not a removal.
        .modifier(WorkspacePageWatcher(local: localWorkspaces, remote: remoteWorkspaces, router: router))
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
                    management(for: target.source)?.rename(target.workspace, to: workspaceRenameText)
                }
                workspaceRenameTarget = nil
            }
        } message: {
            Text("The folder on disk keeps its own name. Clear the field to go back "
                 + "to that name, or to the one in this workspace's wietty.json.")
        }
        // Remove asks first: the workspace goes with its terminals, on whichever Mac
        // serves it.
        .alert(workspaceRemoval?.title ?? "", isPresented: workspaceRemovalIsPresented,
               presenting: workspaceRemoval) { removal in
            Button("Cancel", role: .cancel) { workspaceRemoval = nil }
            Button("Remove", role: .destructive) {
                management(for: removal.source)?.delete(removal.workspace)
                workspaceRemoval = nil
            }
        } message: { removal in
            Text(removal.message)
        }
        .alert("New group", isPresented: newGroupIsPresented) {
            TextField("Name", text: $newGroupText)
            Button("Cancel", role: .cancel) { newGroupTarget = nil }
            Button("Create") {
                if let target = newGroupTarget {
                    management(for: target.source)?.createGroup(named: newGroupText, for: target.workspace)
                }
                newGroupTarget = nil
            }
        } message: {
            Text("The workspace is put in the new group.")
        }
        // Manage groups…, from a section header: that section's groups, each change a
        // request on its store.
        .sheet(item: $manageGroups) { presentation in
            ManageGroupsSheet(model: presentation.model, macName: presentation.macName,
                              onDone: { manageGroups = nil })
        }
        // `+` in a section header: that section's server's folders, over the channel.
        .sheet(item: $directoryBrowser, onDismiss: {
            // Asked only if there is still something to ask, so a stale answer (approved
            // meanwhile, the workspace gone) leaves nothing set.
            if let kept = approvalAfterBrowser, let store = management(for: kept.section)?.store {
                let asking = ConfigApproval.asking(kept, workspaces: store.workspaces, config: store.config)
                approvalAsked = ConfigApproval.asked(after: asking, asked: approvalAsked, otherSheetUp: otherModalIsUp)
            }
            approvalAfterBrowser = nil
        }) { presentation in
            DirectoryBrowserView(model: presentation.model, macName: presentation.macName,
                                 onClose: { directoryBrowser = nil },
                                 onAdded: { result in
                                     approvalAfterBrowser = ConfigApproval.askedAfterAdd(
                                         result, in: presentation.section, by: presentation.id,
                                         current: directoryBrowser?.id)
                                 },
                                 isCurrent: { directoryBrowser?.id == presentation.id })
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
        // The one alert for the window's own sentence, the server's notices and an
        // action that failed, whichever section it was for. See `ActionAlert`.
        .alert(
            shownAlert?.alert.title ?? "",
            isPresented: Binding(
                get: { shownAlert != nil },
                set: { presented in if !presented { dismissAlert(presentedAlert.dismissedByBinding()) } }
            ),
            presenting: shownAlert
        ) { shown in
            if case .choice(let choice) = shown.source {
                // Keep is the cancel action and the default button, so neither Return nor
                // Escape restarts a server and closes its terminals.
                Button(choice.cancel, role: .cancel) {
                    keptBuilds.insert(choice.build)
                    dismissAlert(presentedAlert.dismissedByButton(shown))
                }
                .keyboardShortcut(.defaultAction)
                Button(choice.confirm, role: .destructive) {
                    dismissAlert(presentedAlert.dismissedByButton(shown))
                    restartServer()
                }
            } else {
                Button("OK", role: .cancel) {
                    dismissAlert(presentedAlert.dismissedByButton(shown))
                }
            }
        } message: { shown in
            if let message = shown.alert.message {
                Text(message)
            }
        }
        // The approval sheet, for a workspace of any section (see the modifier).
        .modifier(ConfigApprovalPresenter(asked: $approvalAsked, management: { management(for: $0) }))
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
            windowNotice.sentence = "Select a terminal first, then pick a prompt template."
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

    /// The management of a section's workspaces, on its store, or nil for a
    /// connection that has none any more.
    private func management(for source: SectionSource) -> WorkspaceManagement? {
        switch source {
        case .local:
            return WorkspaceManagement(store: localWorkspaces, requests: localRequests)
        case .connection(let id):
            guard let remoteStore = remoteWorkspaces.stores[id],
                  let requests = remoteRequests.state(for: id) else { return nil }
            // An edited connection gets a new store and keeps its section's requests,
            // so a failure of the old store's request is not the new section's.
            return WorkspaceManagement(store: remoteStore, requests: requests,
                                       storeIsCurrent: { remoteWorkspaces.stores[id] === remoteStore })
        }
    }

    /// What a section header's group picker does: select on the section's store, and
    /// open the groups sheet for it.
    private func groupActions(for source: SectionSource, macName: String) -> SectionGroupActions {
        SectionGroupActions(
            select: { group in management(for: source)?.selectGroup(group) },
            manage: {
                guard let management = management(for: source) else { return }
                let model = ManageGroupsModel(store: management.store, requests: management.requests)
                model.storeIsCurrent = management.storeIsCurrent
                manageGroups = ManageGroupsPresentation(model: model, macName: macName)
            },
            add: { browseFolders(for: source, macName: macName) })
    }

    /// Opens the directory browser on a section's store, to add a workspace there.
    private func browseFolders(for source: SectionSource, macName: String) {
        guard let store = management(for: source)?.store else { return }
        approvalAfterBrowser = nil
        directoryBrowser = DirectoryBrowserPresentation(model: DirectoryBrowserModel(store: store),
                                                        macName: macName, section: source)
    }

    /// Sets the management of a section's workspaces on its actions, with the
    /// window's three dialogs for it, for every section. A card offers it only where
    /// the section's store manages (`WorkspaceCardActions.canManage`).
    private func withManagement(_ actions: SectionActions, in source: SectionSource) -> SectionActions {
        guard let management = management(for: source) else { return actions }
        return actions.managing(management, dialogs: WorkspaceDialogs(
            rename: { workspace in
                // Pre-filled with the name the workspace shows now, so the user edits
                // rather than retypes, and clearing the field is visibly the way to
                // undo a rename.
                workspaceRenameText = workspace.name
                workspaceRenameTarget = (source, workspace.id)
            },
            remove: { workspace in
                // Asked of the state as it is now, for the rows that run.
                workspaceRemoval = management.removal(of: workspace.id, in: source)
            },
            newGroup: { workspace in
                newGroupText = ""
                newGroupTarget = (source, workspace.id)
            }))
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

    /// The build the local store's server names while the store is connected, else nil.
    private var connectedServerBuild: String? {
        localWorkspaces.state == .connected ? localWorkspaces.settings?.server?.build : nil
    }

    /// Restart Server: stops the server of another build and launches this app's own
    /// (`ServerControl.restart`). A failure is the window's sentence, once: a launch that
    /// failed is also `runtime.failure`, which says the same sentence and is joined only
    /// once (`WindowNotice.serverFailed`).
    private func restartServer() {
        let control = ServerControl(store: localWorkspaces, runtime: runtime)
        Task {
            // `.busy` (a stop or a restart already under way) says nothing.
            if case .failed(let sentence) = await control.restart() {
                windowNotice.serverFailed(sentence)
            }
        }
    }

    /// The local store dropped: a server that died is launched again and the window
    /// says so; one that died again says so and is offered in the section. A launch
    /// that failed is `runtime.failure`, said by its own `.onChange`.
    private func serverLost() {
        let control = ServerControl(store: localWorkspaces, runtime: runtime)
        Task {
            switch await control.lost() {
            case .relaunched: windowNotice.serverFailed(ServerLoss.relaunchedSentence)
            case .offered(.diedAgain): windowNotice.serverFailed(ServerLoss.diedAgainSentence)
            case .nothing, .busy, .failed, .offered: break
            }
        }
    }

    /// Start Server, from the local section. A server that died again before the store
    /// connected to it is said, as `serverLost` says it (the store never connected, so
    /// that drop is not heard twice).
    private func startServer() {
        let control = ServerControl(store: localWorkspaces, runtime: runtime)
        Task {
            if case .offered(.diedAgain) = await control.startServer() {
                windowNotice.serverFailed(ServerLoss.diedAgainSentence)
            }
        }
    }

    /// The local store's connection and, while it is connected, its server's setup error.
    private var seenServerSetupError: ServerSetupErrorStep.Seen {
        let connected = localWorkspaces.state == .connected
        return .init(connected: connected,
                     error: connected ? localWorkspaces.settings?.server?.setupError : nil)
    }

    /// What the alert shows now, or nil for no alert. The local store's notices
    /// count for none while it has no `notices` part, nor while it is not connected.
    private var shownAlert: ShownAlert? {
        ActionAlert.shown(window: windowNotice.sentence, choice: windowNotice.choice,
                          notices: localWorkspaces.state == .connected
                              ? (localWorkspaces.notices ?? []) : [],
                          dismissed: dismissedNotices,
                          failure: actionFailure)
    }

    /// Takes away the alert that was dismissed, and only that one: whatever waited
    /// behind it is shown next.
    ///
    /// One press of OK arrives here twice, from the button and from `isPresented`
    /// being set to false, in either order. `presentedAlert` pairs the two halves:
    /// the second names no alert and does nothing, even when the next alert was put
    /// up between them. A dismissal with no button press (if the system makes one)
    /// names the alert that was up. And `ActionAlert.afterDismissing` changes nothing
    /// when it is asked twice for the same alert.
    private func dismissAlert(_ dismissed: ShownAlert?) {
        Self.dismissAlert(dismissed, window: windowNotice, dismissedNotices: &dismissedNotices,
                          failure: &actionFailure, local: localWorkspaces, requests: localRequests)
    }

    /// What one dismissal does, apart from the view so a test can run it: the
    /// source is emptied by `ActionAlert.afterDismissing`, and a notice it took is
    /// sent once as `notice.dismiss` on the local store, through the local section's
    /// requests with no banner for a refusal. A refused dismissal leaves the notice in
    /// the state and its id in `dismissedNotices`, so this window does not show it
    /// again. Answers the request's task, which only a test awaits, or nil when
    /// nothing was sent.
    @discardableResult
    static func dismissAlert(_ dismissed: ShownAlert?, window: WindowNotice, dismissedNotices: inout Set<UUID>,
                             failure: inout ActionAlert?, local: WorkspaceStore,
                             requests: SectionRequests) -> Task<Void, Never>? {
        guard let dismissed else { return nil }
        let left = ActionAlert.afterDismissing(dismissed, window: window.sentence, choice: window.choice,
                                               dismissedNotices: dismissedNotices, failure: failure)
        if window.sentence != left.window { window.sentence = left.window }
        if window.choice != left.choice { window.choice = left.choice }
        if dismissedNotices != left.dismissedNotices { dismissedNotices = left.dismissedNotices }
        if failure != left.failure { failure = left.failure }
        guard let notice = left.dismissNotice else { return nil }
        return requests.run(reports: { false }) { try await local.dismissNotice(notice) }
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

    private var workspaceRemovalIsPresented: Binding<Bool> {
        Binding(
            get: { workspaceRemoval != nil },
            set: { presented in if !presented { workspaceRemoval = nil } }
        )
    }

    private var newGroupIsPresented: Binding<Bool> {
        Binding(
            get: { newGroupTarget != nil },
            set: { presented in if !presented { newGroupTarget = nil } }
        )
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
                       let busy = remoteBusy.state(for: connection.id),
                       let requests = remoteRequests.state(for: connection.id) {
                        WorkspaceSectionView(
                            store: remoteStore,
                            connection: connection,
                            sections: sections,
                            actions: remoteActions(on: remoteStore, connection: connection.id, busy: busy),
                            busy: busy,
                            requests: requests,
                            groupActions: groupActions(for: .connection(connection.id),
                                                       macName: connection.name),
                            selectedRow: paneSelection.row(in: .connection(connection.id)),
                            selection: paneSelection,
                            onRemoveConnection: {
                                remoteConnections.remove(id: connection.id)
                                remoteWorkspaces.sync()
                            }
                        )
                    }
                }
            }
        }
        .sidebarTopBar(buttons: localSectionButtons,
                       background: preferences.sidebarColors.background)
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
        Self.localSectionButtons(refresh: refreshGit)
    }

    /// The sidebar's buttons, in the window's top row (`SidebarTopBar`). They act on
    /// the local workspaces, and used to sit in the Local header.
    ///
    /// A static function taking its actions rather than a computed property, so
    /// which buttons the row shows is asserted in CI rather than only checkable
    /// by looking at the window.
    static func localSectionButtons(refresh: @escaping () -> Void)
        -> [SidebarSectionHeaderView.ButtonSpec] {
        [.init(system: "arrow.clockwise", help: "Refresh git status", action: refresh)]
    }

    /// The Local header, and whether the section under it is collapsed. Titled only
    /// while there is a remote section to tell it apart from; see `LocalSectionHeader`.
    private var localHeader: LocalSectionHeader {
        .resolve(hasRemoteConnections: !remoteConnections.connections.isEmpty,
                 storedCollapsed: sections.isCollapsed(WorkspaceSectionView.localKey))
    }

    /// This Mac's own section: a `WorkspaceSectionView` on the store of its own
    /// core, as a section of another Mac is one on that Mac's store. What the window
    /// keeps for it reaches it beside the store (`LocalSection`).
    ///
    /// The group filter is the store's selected group, as in every section
    /// (`WorkspaceSectionView.shown`). It hides rows without removing anything, so a
    /// hidden workspace's terminal keeps running and the pane is left undisturbed.
    private var localSection: some View {
        WorkspaceSectionView(
            store: localWorkspaces,
            local: LocalSection(header: localHeader, selection: paneSelection,
                               startOffer: runtime.startOffer, starting: runtime.isControlling,
                               onStartServer: startServer),
            sections: sections,
            actions: localActions(),
            busy: localBusy,
            requests: localRequests,
            groupActions: groupActions(for: .local, macName: "This Mac"))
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

    // MARK: - What the cards mark

    /// The name of the process of a workspace of `section` whose log the pane is
    /// showing, or nil. A test's log and a check's are not a process row's, so they
    /// mark none, and neither does a log of another section.
    static func selectedProcess(_ selection: PaneSelection, in workspace: UUID,
                                section: SectionSource = .local) -> String? {
        guard case let .processLog(log) = selection, log.section == section,
              log.job.workspace == workspace, log.job.kind == .process else { return nil }
        return log.job.name
    }

    // MARK: - The local section's actions

    /// What the local section can do: everything.
    ///
    /// The nine requests of the control channel are requests on the local store, as a
    /// remote section's are on its own (`SectionActions.local`): awaited one at a time,
    /// with the sidebar busy meanwhile, and a thrown `ControlError` put in the
    /// window's alert. `ProjectStore` is not called for them, and they raise no
    /// notice of the server.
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
    /// Renaming, grouping, removing, moving and collapsing a workspace are the
    /// channel's too, as in every section (`withManagement`), and report in the
    /// section (`SectionRequests`).
    ///
    /// Processes, tests and checks are the channel's too, as in every section
    /// (`JobActions`), and report in the section (`SectionRequests`).
    ///
    /// A workspace's config is the channel's too (`ConfigActions`), and reports in the
    /// section.
    ///
    /// - Parameter reports: whether a failure of one of the requests is put in the alert.
    private func localActions(reports: @escaping @MainActor (any Error) -> Bool = { _ in true })
        -> SectionActions {
        var actions = withManagement(withDialogs(SectionActions.local(
            on: localWorkspaces, busy: localBusy,
            failed: { action, error in
                guard reports(error) else { return }
                if let alert = ActionAlert.failed(action, on: nil, error: error) {
                    actionFailure = alert
                }
            },
            selection: { paneSelection },
            show: { router.show($0, local: selection) }), in: .local), in: .local)
        actions.addWorkspace = { browseFolders(for: .local, macName: "This Mac") }
        actions.config = ConfigActions.make(store: localWorkspaces, requests: localRequests,
                                            edit: { router.show(.workspaceSettings(WorkspaceAddress(section: .local, workspace: $0))) },
                                            askApproval: { askApproval(for: $0, in: .local) })
        actions.jobs = JobActions.make(store: localWorkspaces, requests: localRequests, section: .local,
                                       show: { router.show(.log($0)) })
        return actions
    }

    /// A card's marker, and the answer to this window's ⟳ or Enable config sync: asks
    /// about the workspace's pending lines, in its section, only when lines wait and
    /// nothing else is up (`ConfigApproval.asked(after:)`). The answer can come late, so an
    /// open sheet is left as it is.
    private func askApproval(for workspace: UUID, in section: SectionSource) {
        guard let store = management(for: section)?.store else { return }
        let asking = ConfigApproval.asking(WorkspaceAddress(section: section, workspace: workspace),
                                           workspaces: store.workspaces, config: store.config)
        let next = ConfigApproval.asked(after: asking, asked: approvalAsked, otherSheetUp: otherModalIsUp)
        if next != approvalAsked { approvalAsked = next }
    }

    /// Whether a sheet or an alert of the window other than the approval sheet is up.
    private var otherModalIsUp: Bool {
        directoryBrowser != nil || manageGroups != nil || promptTemplatePresentation.isPresented
            || renameTarget != nil || workspaceRenameTarget != nil || workspaceRemoval != nil
            || newGroupTarget != nil || agentArgumentsTarget != nil || shownAlert != nil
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

    // MARK: - A remote section's actions

    /// What a section of another Mac can do: the nine requests of its `WorkspaceStore`,
    /// awaited one at a time per connection (`SectionBusy`), with what three of them
    /// mean for this window's pane. A thrown error is put in the window's alert. And
    /// the management of its workspaces, offered where that Mac manages
    /// (`withManagement`), and its processes, tests and checks (`JobActions`), offered
    /// where that Mac sends a `jobs` part, both of which report in the section.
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
    /// (`TerminalPaneView`), so a restart by anyone is followed by the state that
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
        let selecting = actions.selecting(in: .connection(connection),
                                          isBusy: { busy.isBusy },
                                          selection: { paneSelection },
                                          storeIsCurrent: { storeIsCurrent() },
                                          show: { router.show($0, local: selection) })
        var managed = withManagement(withDialogs(selecting, in: .connection(connection)),
                                     in: .connection(connection))
        if let requests = remoteRequests.state(for: connection) {
            // An edited connection keeps its section's requests and gets a new store,
            // so a failure of the old store's request is not the new section's.
            managed.jobs = JobActions.make(store: remoteStore, requests: requests,
                                           section: .connection(connection),
                                           reports: { storeIsCurrent() },
                                           show: { router.show(.log($0)) })
            managed.config = ConfigActions.make(store: remoteStore, requests: requests,
                                                reports: { storeIsCurrent() },
                                                edit: { router.show(.workspaceSettings(WorkspaceAddress(
                                                    section: .connection(connection), workspace: $0))) },
                                                askApproval: { askApproval(for: $0, in: .connection(connection)) })
        }
        return managed
    }

    // MARK: - Events and bells

    /// Reads the events of this Mac's store, and wires a tapped banner back to
    /// whatever shows a terminal. The stores of other Macs are followed as they come
    /// (`followRemoteEvents`). Idempotent: `task` can run again for the same window,
    /// and a store's events have one reader.
    ///
    /// Called before `runtime.start` starts the local store, so the tap has somewhere
    /// to go before any bell can ring. An event raised before this ran waits in the
    /// store.
    private func startEvents() {
        bells.onTap = { target in showBell(target) }
        guard eventRouter == nil else { return }
        let events = ControlEventRouter(bells: bells, context: .init(
            appIsFrontmost: { NSApp.isActive },
            selection: { paneSelection },
            sound: { preferences.bellSound },
            // The connection's own name, because a banner of another Mac says
            // nothing useful without which Mac it came from.
            connectionName: { id in remoteConnections.connections.first { $0.id == id }?.name },
            // MCP asked for a row of this Mac: it becomes the selection, and takes
            // away what covers the terminal, as a tap on it does.
            showLocal: { row in router.show(row, local: selection) }))
        eventRouter = events
        events.follow(localWorkspaces, as: .local)
    }

    /// A key typed in a pane answers the bell the row it shows rang, in this Mac's own
    /// pane (by its session) and in a pane of another Mac's terminal (the row the pane
    /// shows). The request is the section store's `clearAttention(terminal:)`, sent
    /// at most once per bell (`TypedKeyAttention`), and not through the section's busy
    /// state: a typed key is never refused.
    private func wireTypedKeys() {
        let local = localWorkspaces
        let remote = remoteWorkspaces
        let attention = TypedKeyAttention { address in
            switch address.source {
            case .local:
                try await local.clearAttention(terminal: address.terminal)
            case .connection(let id):
                guard let store = remote.stores[id] else { throw TypedKeyError.noConnection }
                try await store.clearAttention(terminal: address.terminal)
            }
        }
        // Every surface reports its keys here, and the pane that has it says which row
        // the key answers: of this Mac by the pane's session, of another Mac the row the
        // pane shows.
        let panes = terminals.panes
        terminals.onUserTyped { surface in
            attention.typed(inSurface: surface, panes: panes, selection: paneSelection,
                            workspaces: { workspaces(of: $0) })
        }
    }

    /// The `close_surface` key binding pressed in the pane of a terminal of this Mac
    /// closes its row, through the local section's `close`, as the row's menu does.
    /// The row is the one the local state has with the pane's session; one no state
    /// has is not closed. A pane of another Mac's terminal never asks
    /// (`TerminalPanePolicy.closeRequestClosesRow`).
    private func wirePaneCloses() {
        terminals.panes?.onCloseRow = LocalRows.closeHandler(
            workspaces: { localWorkspaces.workspaces },
            close: { row, workspace in try await localActions().close(row, workspace) })
    }

    /// Follows the events of every connection's store, and ends those of stores
    /// that are no longer a connection's.
    private func followRemoteEvents() {
        guard let eventRouter else { return }
        let stores = remoteWorkspaces.stores
        eventRouter.keep(stores)
        for (id, store) in stores {
            eventRouter.follow(store, as: .connection(id))
        }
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
            // A tap can launch the app, and is then handled before the local store
            // has a state: it waits for the first one, or for the store to say it
            // cannot connect (`BellTap.firstState`).
            //
            // A tap that comes while another local action is awaited waits for that
            // one to end. A tap always activated its row, and one made at a bad
            // moment must not be lost: the banner is gone once it was tapped. The
            // row is looked up in the local store's state after both waits, as it is
            // by then: a notification outlives the row it is about, also a row the
            // awaited action closed, and a row that is gone is nothing to activate
            // and nothing to report (`BellTap.local`, `BellTap.reports`).
            //
            // Nothing suspends between the second wait and the activation's own claim
            // of the section, so two taps that waited are sent one after the other.
            let activate = localActions(reports: BellTap.reports).activate
            let local = localWorkspaces
            Task {
                await BellTap.firstState(of: local)
                await localBusy.whenIdle()
                guard let found = BellTap.local(row.terminal, workspaces: local.workspaces) else { return }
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

/// Why a typed key's request could not be sent.
private enum TypedKeyError: Error {
    /// The connection the row belongs to is gone.
    case noConnection
}

/// The groups sheet that is up: the model of the section that opened it, and that
/// section's name for the sheet's title.
struct ManageGroupsPresentation: Identifiable {
    let model: ManageGroupsModel
    let macName: String
    var id: ObjectIdentifier { ObjectIdentifier(model) }
}
