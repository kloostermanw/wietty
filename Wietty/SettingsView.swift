import SwiftUI
import WiettyCore
import WiettyShared

struct SettingsView: View {
    /// This Mac's own section's store: the server's fields draw its `settings` part and
    /// send `settings.update` on it, and the Agents tab draws its `agents` part and
    /// sends the `agent.*` requests on it (`ServerSettingsEdits`).
    let local: WorkspaceStore
    /// The local section's requests, whose message is the banner drawn on top of the
    /// page, as on the Edit workspace page.
    let requests: SectionRequests
    /// This Mac's own view of the settings. See `UIPreferences`.
    @Bindable var preferences: UIPreferences
    let remoteConnections: RemoteConnectionsStore
    let remoteWorkspaces: WorkspaceStoresController
    /// The app's own notifier, not one built here: the permission the Notifications
    /// tab reports has to be the permission the bells are subject to.
    let bells: BellNotifier
    /// The app's own setting, for the same reason `bells` is the app's own notifier:
    /// a toggle reporting a config the live surfaces are not running on would be
    /// worse than no toggle.
    let desktopNotifications: DesktopNotificationSetting
    /// The terminal's colours, for the same reason: the wells write the file the live
    /// surfaces reload, so this has to be the app's own instance.
    let ghosttyColors: GhosttyColorSettings
    /// The prompt templates, the app's own store for the same reason the others are:
    /// the popup lists what this page edits, so both must read the one store.
    let promptTemplates: PromptTemplateStore

    /// View state, not a preference. The panel is destroyed when the pane shows
    /// anything else, so this resets on the way back in, which is what a user who
    /// left through a terminal row expects. Persisting it would reopen settings on
    /// whatever they last touched, months later.
    @State private var tab = SettingsTab.default

    /// The server fields' drafts against the `settings` part (`SettingDraft`).
    @State private var drafts: ServerFieldDrafts
    /// The Remote tab's URL, which holds the token: here and nowhere else.
    @State private var remoteLink: RemoteAccessLink

    // Held here rather than inside the tab's own view, so a half typed connection
    // survives a look at another tab. Leaving the panel altogether still discards
    // it: the pane destroys the panel when it shows anything else.
    @State private var newName = ""
    @State private var newHost = ""
    @State private var newPort = "7434"
    @State private var newToken = ""
    // The same, for the agent being added on the Agents tab.
    @State private var newAgentName = ""
    @State private var newAgentCommand = ""
    @State private var newAgentArguments = ""
    /// True while "Add Agent"'s request is on its way, which disables the button.
    @State private var addingAgent = false
    /// See `ReorderableForEach`'s `ends` and `stateMark`, for the agents' list.
    @State private var agentDragEnds = 0
    @State private var agentStateMark = 0
    // And for the template being added on the Prompt templates tab.
    @State private var newTemplateName = ""
    @State private var newTemplateSummary = ""
    @State private var newTemplateHint = ""
    @State private var newTemplateBody = ""

    /// - Parameters:
    ///   - tab: which tab is up. Defaults to the one the panel opens on; only the
    ///     tests pass anything else, because only one tab's subtree is built at a time
    ///     and a render test that could not choose would cover one fifth of the panel
    ///     while looking like it covered all of it.
    ///   - remoteLink: the Remote tab's URL. A new one by default, which asks when the
    ///     tab is shown; only the tests pass one that has an answer, because the ask
    ///     does not run under `ImageRenderer` and the URL and QR block would otherwise
    ///     never be drawn there.
    init(local: WorkspaceStore,
         requests: SectionRequests,
         preferences: UIPreferences,
         remoteConnections: RemoteConnectionsStore,
         remoteWorkspaces: WorkspaceStoresController,
         bells: BellNotifier,
         desktopNotifications: DesktopNotificationSetting,
         ghosttyColors: GhosttyColorSettings,
         promptTemplates: PromptTemplateStore,
         tab: SettingsTab = .default,
         remoteLink: RemoteAccessLink = RemoteAccessLink()) {
        self.local = local
        self.requests = requests
        _preferences = Bindable(wrappedValue: preferences)
        self.remoteConnections = remoteConnections
        self.remoteWorkspaces = remoteWorkspaces
        self.bells = bells
        self.desktopNotifications = desktopNotifications
        self.ghosttyColors = ghosttyColors
        self.promptTemplates = promptTemplates
        _tab = State(initialValue: tab)
        _remoteLink = State(initialValue: remoteLink)
        _drafts = State(initialValue: ServerFieldDrafts(ServerSettingsContent.resolve(local.settings,
                                                                  connected: local.state == .connected).shown))
    }

    /// What the server's fields draw, read from the local store each time the body is.
    /// Not private, so a test can see what a page over a store resolves to.
    var server: ServerSettingsContent {
        .resolve(local.settings, connected: local.state == .connected)
    }

    /// The agents the Agents tab lists: the local store's `agents` part, and none while
    /// the server is unreachable. Not private, for the same reason `server` is not.
    var agents: [Agent] { server.acceptsChanges ? local.agents : [] }

    var body: some View {
        VStack(spacing: 0) {
            // Outside the form on purpose: the form scrolls, and a control that
            // scrolled with it would be off screen exactly when a user who has read
            // to the bottom of one tab wants the next.
            Picker("Settings tab", selection: $tab) {
                ForEach(SettingsTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
            content
        }
        // No width of its own. As a window it was a fixed 380 points, which in a
        // column whose width is a divider the user drags would leave dead space
        // beside it. The grouped form scrolls, so the height it is offered is
        // whatever the window has left under the bar and the tab control.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // State that arrives replaces a draft that was not edited (`SettingDraft`).
        // Keyed on what is resolved, so a reconnect with the settings the store kept
        // (a page made while not connected) still brings them.
        .onChange(of: server) { _, content in drafts.arrive(content) }
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .general:
            form(notice: server.notice(on: .general)) {
                scrollbackSection
                periodicChecksSection
                colorsSection
                terminalColorsSection
            }
            // Re-read the terminal colours on the way into the tab, the same as the
            // Notifications tab re-reads its own setting and for the same reason: the
            // file is an ordinary one the user can edit while the window is open, so a
            // well showing the launch-time value would be the one place that is wrong
            // about it.
            .task { ghosttyColors.refresh() }
        case .notifications:
            form(notice: server.notice(on: .notifications)) {
                NotificationSettings(local: local, requests: requests, preferences: preferences,
                                     bells: bells, desktopNotifications: desktopNotifications)
            }
        case .agents:
            form(notice: server.notice(on: .agents)) { agentsSection }
                // A row dropped on the tab but on no row: refused, so nothing is sent,
                // and the dragged order goes. Every state of the list is a mark.
                .onDrop(of: [.text], isTargeted: nil) { _ in
                    agentDragEnds += 1
                    return false
                }
                .onChange(of: local.agents) { agentStateMark += 1 }
        case .promptTemplates:
            form { promptTemplatesSection }
                // Re-read the directory on the way into the tab, the same as the
                // terminal colours are re-read, and for the same reason: the files are
                // the user's to add or edit outside the app while the window is open.
                .task { promptTemplates.reload() }
        case .remote:
            form(notice: server.notice(on: .remote)) {
                remoteAccessSection
                remoteConnectionsSection
            }
            // On the way into the tab, and again when the part's `remote.enabled` or
            // `remote.port` changes. A newer ask drops an older answer
            // (`RemoteAccessLink`), a URL answered for the same key stays drawn until the
            // new answer, and turning remote access off clears the URL.
            .task(id: remoteLinkKey) {
                await remoteLink.refresh(on: local, requests: requests, enabled: remoteLinkKey.enabled,
                                         port: remoteLinkKey.port)
            }
        case .mcp:
            form(notice: server.notice(on: .mcp)) { mcpSection }
        }
    }

    /// The one grouped form every tab with settings in it draws, so the tabs cannot
    /// drift in style or in how they fill the pane.
    ///
    /// The field style is set here rather than at each field for the same reason.
    /// `textFieldStyle` travels down the environment, so this one line reaches every
    /// `TextField` and `SecureField` in every tab, and a field added later gets it
    /// without anyone remembering to. Without it a grouped form draws a field as its
    /// label and its value as plain right aligned text, with no border and no
    /// background of its own: nothing said the value was editable, and an empty field
    /// was invisible, indistinguishable from a caption.
    ///
    /// On top of every tab, the local section's banner, the last refusal in the
    /// server's words, with a button that dismisses it. Under it the tab's `notice`
    /// (`ServerSettingsContent.notice(on:)`): on each tab with a server field, while the
    /// local server is unreachable, the one line that says so; those fields are
    /// disabled meanwhile.
    private func form<Content: View>(notice: String? = nil,
                                     @ViewBuilder _ content: () -> Content) -> some View {
        Form {
            if let message = requests.message {
                Section {
                    HStack(alignment: .firstTextBaseline) {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Button { [requests] in requests.dismiss() } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless)
                        .help("Dismiss")
                    }
                }
            }
            if let notice {
                Section {
                    Label(notice, systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(.secondary)
                }
            }
            content()
        }
        .formStyle(.grouped)
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The list is the local store's `agents` part, and each change is a request on that
    /// store (`ServerSettingsEdits`): nothing changes here ahead of the answer, and a
    /// refusal is the section's banner. A drag sends one `agent.move` on the drop.
    @ViewBuilder private var agentsSection: some View {
        let agents = agents
        ListSettingsSection(title: "Agents", isEmpty: agents.isEmpty) {
            ReorderableForEach(items: agents, ends: agentDragEnds, stateMark: agentStateMark,
                               onForeignDrop: { agentDragEnds += 1 },
                               onDrop: { [local, requests] agent, dropped, _ in
                                   // Awaited, so the drag's order is drawn until the answer,
                                   // by which time the state has the move.
                                   _ = await ServerSettingsEdits.moveAgent(agent, dropped: dropped,
                                                                           on: local, requests: requests)
                               }) { agent in
                AgentRow(agent: agent,
                         onUpdate: { [local, requests] in
                             await ServerSettingsEdits.updateAgent($0, on: local, requests: requests)
                         },
                         onDelete: { [local, requests] in
                             ServerSettingsEdits.deleteAgent(agent.id, on: local, requests: requests)
                         })
            }
        } addForm: { collapse in
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $newAgentName)
                TextField("Command", text: $newAgentCommand)
                TextField("Default Arguments", text: $newAgentArguments)
                HStack {
                    Spacer()
                    Button("Add Agent") { Task { if await addAgent() { collapse() } } }
                        .disabled(!newAgent.isValid || addingAgent)
                }
            }
            .disabled(!server.acceptsChanges)
        } footer: {
            Text("Each agent is one entry in a workspace's \"Add Agent\" menu. Starting "
                 + "one opens a terminal in that workspace and types the command, "
                 + "followed by its arguments. \"Add Agent with args\" asks for other "
                 + "arguments first, starting from the ones here.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var promptTemplatesSection: some View {
        ListSettingsSection(title: "Prompt templates", isEmpty: promptTemplates.templates.isEmpty) {
            ForEach(promptTemplates.templates) { template in
                PromptTemplateRow(template: template,
                                  onUpdate: { promptTemplates.update($0) },
                                  onDelete: { promptTemplates.remove(template) })
            }
        } addForm: { collapse in
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $newTemplateName)
                TextField("Description", text: $newTemplateSummary)
                TextField("Argument hint (for example <ticket-id> <area>)", text: $newTemplateHint)
                PromptBodyEditor(text: $newTemplateBody)
                HStack {
                    Spacer()
                    Button("Add Template") { if addTemplate() { collapse() } }
                        .disabled(!newTemplate.isValid)
                }
            }
        } footer: {
            if let error = promptTemplates.lastError {
                // Neutral wording: `lastError` carries both write failures (a save that
                // could not reach disk) and read failures (a file that could not be
                // listed or read), so it must not name only one of them.
                Label("Prompt templates: \(error)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            Text("Each template is a prompt the popup types into the focused terminal, "
                 + "leaving the cursor there so you can edit before sending it. Use $1, "
                 + "$2 for values the popup asks for, and $ARGUMENTS for all of them. "
                 + "Templates are markdown files in ~/.config/wietty/prompt_templates.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var mcpSection: some View {
        let status = server.mcpStatus
        Section {
            portField("MCP server", value: mcpPortValue)
                .disabled(!server.acceptsChanges)
            HStack {
                Label(status.detail, systemImage: StatusBarView.symbol(for: status.health))
                    .font(.caption)
                    .foregroundStyle(StatusBarView.color(for: status.health))
                Spacer()
                Button("Restart") { ServerSettingsEdits.restartMCP(on: local, requests: requests) }
                    .disabled(!server.acceptsChanges)
            }
            Text("The loopback TCP port the MCP server listens on. It restarts on the new port as soon as you change it. See docs/mcp.md.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The toggle and the port are fields of the `settings` part. The URL and its QR
    /// code are `remoteLink`'s, asked for when the tab is shown with remote access on
    /// and again when the part's `remote.enabled` or `remote.port` changes; turning it
    /// off clears them.
    @ViewBuilder private var remoteAccessSection: some View {
        let remote = server.shown.remote
        Section("Remote access (experimental)") {
            Toggle("Enable LAN remote terminal", isOn: remoteEnabledValue)
                .disabled(!server.acceptsChanges)
            portField("Port", value: remotePortValue)
                .disabled(!server.acceptsChanges)
            if let error = remote.error {
                Label("Server did not start: \(error)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            if remote.enabled {
                if let url = remoteLink.url {
                    Text(url).font(.caption).textSelection(.enabled)
                    if let qr = QRCode.image(from: url) {
                        Image(nsImage: qr).interpolation(.none).resizable()
                            .frame(width: 140, height: 140)
                    }
                } else if remoteLink.asked {
                    Text("No active network interface found.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Serves a browser terminal to other devices on your local network, on the TCP port above. Anyone with this URL can read and type into your sessions. Traffic is unencrypted, so use it only on trusted networks.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// What the Remote tab's URL is asked again for: the part's `remote.enabled` and
    /// `remote.port`. Not enabled while there is no part, which clears the URL.
    private struct RemoteLinkKey: Equatable {
        let enabled: Bool
        let port: Int
    }

    private var remoteLinkKey: RemoteLinkKey {
        let remote = server.shown.remote
        return RemoteLinkKey(enabled: server.acceptsChanges && remote.enabled, port: remote.port)
    }

    @ViewBuilder private var remoteConnectionsSection: some View {
        ListSettingsSection(title: "Remote connections", isEmpty: remoteConnections.connections.isEmpty) {
            ForEach(remoteConnections.connections) { connection in
                RemoteConnectionRow(
                    connection: connection,
                    onUpdate: { updated in
                        remoteConnections.update(updated)
                        remoteWorkspaces.sync()
                    },
                    onDelete: {
                        remoteConnections.remove(id: connection.id)
                        remoteWorkspaces.sync()
                    }
                )
            }
        } addForm: { collapse in
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $newName)
                TextField("Host", text: $newHost)
                NarrowFieldRow("Port") { TextField("Port", text: $newPort) }
                SecureField("Token", text: $newToken)
                HStack {
                    Spacer()
                    Button("Add connection") { if addConnection() { collapse() } }
                        .disabled(!newConnectionIsValid)
                }
            }
        } footer: {
            Text("Connect to another Mac running Wietty with its LAN remote terminal enabled. Enter the host, port, and token shown in that Mac's Settings.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// How much history the server keeps per terminal for the viewers it sends a
    /// snapshot to. First in the tab, as its one setting about terminals; it applies
    /// to terminals opened afterwards. The bounds, the step and the caption are
    /// `ScrollbackControl`'s.
    @ViewBuilder private var scrollbackSection: some View {
        Section("Terminal history") {
            scrollbackStepper
                .disabled(!server.acceptsChanges)
            Text(ScrollbackControl.caption())
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The section's one control, bound to the field's draft, so a click sends
    /// `settings.update` with `scrollback_lines` and the server clamps and persists.
    /// Not private, so a test can click this stepper and see what is sent. That the
    /// section draws it, and that its arrows call the right method, no test proves.
    var scrollbackStepper: ScrollbackStepper {
        ScrollbackStepper(lines: serverField(.scrollbackLines, draft: $drafts.scrollbackLines))
    }

    @ViewBuilder private var periodicChecksSection: some View {
        Section("Periodic checks") {
            Group {
                intervalStepper("Fast", value: fastIntervalValue, range: CheckIntervals.fastRange)
                intervalStepper("Normal", value: normalIntervalValue, range: CheckIntervals.normalRange)
                intervalStepper("Slow", value: slowIntervalValue, range: CheckIntervals.slowRange)
            }
            .disabled(!server.acceptsChanges)
            Text("Seconds between checks for each tier. Which check runs at which tier depends on context (collapsed vs expanded workspace, pending CI, attention). See docs/periodic-checks.md.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Wietty's own UI colours. Each well is empty until it is set, and a set colour
    /// shows a reset that clears it back to the default. Persisted to
    /// `~/.config/wietty/config`; the terminal's own colours are the next section.
    @ViewBuilder private var colorsSection: some View {
        Section("Colors") {
            ColorSettingRow("Background", default: Self.defaultBackground,
                            color: $preferences.sidebarColors.background)
            ColorSettingRow("Foreground", default: Self.defaultForeground,
                            color: $preferences.sidebarColors.foreground)
            ColorSettingRow("Active workspace background", default: Self.defaultActiveBackground,
                            color: $preferences.sidebarColors.activeWorkspaceBackground)
            ColorSettingRow("Active workspace foreground", default: Self.defaultForeground,
                            color: $preferences.sidebarColors.activeWorkspaceForeground)
            ColorSettingRow("Active terminal row background", default: Self.defaultActiveRowBackground,
                            color: $preferences.sidebarColors.activeTerminalRowBackground)
            ColorSettingRow("Active terminal row foreground", default: Self.defaultForeground,
                            color: $preferences.sidebarColors.activeTerminalRowForeground)
            ColorSettingRow("Issue/PR pill background", default: Self.defaultPillBackground,
                            color: $preferences.sidebarColors.pillBackground)
            ColorSettingRow("Issue/PR pill foreground", default: Self.defaultPillForeground,
                            color: $preferences.sidebarColors.pillForeground)
            Text("Colours for Wietty's own sidebar. A colour left unset keeps the system default; the reset button beside a colour clears it back to that.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The terminal's colours, written to `ghostty.cfg` and reloaded live. These are
    /// libghostty's to apply, so they go through `GhosttyColorSettings` rather than
    /// the store. A row shows the value Wietty is forcing, not what an untouched
    /// terminal resolves to from the user's own theme.
    @ViewBuilder private var terminalColorsSection: some View {
        Section("Ghostty colors") {
            terminalColorRow("Background", key: GhosttyOverrideFile.ColorKey.background,
                             default: .black)
            terminalColorRow("Foreground", key: GhosttyOverrideFile.ColorKey.foreground,
                             default: .white)
            terminalColorRow("Cursor", key: GhosttyOverrideFile.ColorKey.cursor,
                             default: .white)
            terminalColorRow("Cursor text", key: GhosttyOverrideFile.ColorKey.cursorText,
                             default: .black)
            terminalColorRow("Selection background", key: GhosttyOverrideFile.ColorKey.selectionBackground,
                             default: .gray)
            terminalColorRow("Selection foreground", key: GhosttyOverrideFile.ColorKey.selectionForeground,
                             default: .white)
            if let failure = ghosttyColors.writeFailure {
                Label("Could not save that: \(failure)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            Text("Written to \(ghosttyColors.fileURL.path), which Wietty loads after your own Ghostty config so what is set here wins for Wietty's terminals. Ghostty.app is not affected. A colour left unset keeps your own theme's; the reset button clears one back to that.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// One terminal-colour row. The binding does not write the store: it drives
    /// `GhosttyColorSettings`, which writes the file and reloads the live config, so a
    /// plain `@Bindable` binding would skip the reload and leave open terminals stale.
    private func terminalColorRow(_ title: String, key: String, default fallback: Color) -> some View {
        ColorSettingRow(title, default: fallback, color: Binding(
            get: { ghosttyColors.color(for: key) },
            set: { ghosttyColors.setColor(key, to: $0) }
        ))
    }

    // The swatch a well shows before a colour is set. Three are the real current
    // default, so the well previews what the sidebar draws today: the window
    // background, the label colour, and the selected row's own `#292b34`. The active
    // workspace background is the exception, because an unset active card draws no
    // background at all: its swatch is an indicative starting colour rather than a
    // preview of a default there is none of.
    private static let defaultBackground = Color(nsColor: .windowBackgroundColor)
    private static let defaultForeground = Color(nsColor: .labelColor)
    private static let defaultActiveBackground = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    private static let defaultActiveRowBackground = Color(nsColor: SidebarRowBackground.selectedFill)
    // The pill swatches preview what an unset pill draws today: the faint accent wash
    // behind an Issue/PR pill, and the accent the pill's text takes from `.tint`.
    private static let defaultPillBackground = IssuePRPillColors.fill(override: nil)
    private static let defaultPillForeground = IssuePRPillColors.text(override: nil)

    private var newConnectionIsValid: Bool {
        !newName.trimmingCharacters(in: .whitespaces).isEmpty
            && !newHost.trimmingCharacters(in: .whitespaces).isEmpty
            && Int(newPort) != nil
            && !newToken.isEmpty
    }

    /// What the fields under the list currently describe. Built rather than stored,
    /// so "is this addable" and "what gets added" cannot disagree.
    private var newAgent: AgentDefinition {
        AgentDefinition(name: newAgentName, command: newAgentCommand,
                        defaultArguments: newAgentArguments)
    }

    /// Sends `agent.create`, and clears the form only when the server took it: on a
    /// refusal the form keeps what was typed under the section's banner.
    private func addAgent() async -> Bool {
        guard newAgent.isValid, !addingAgent else { return false }
        addingAgent = true
        defer { addingAgent = false }
        guard await ServerSettingsEdits.createAgent(name: newAgentName, command: newAgentCommand,
                                                    defaultArguments: newAgentArguments,
                                                    on: local, requests: requests) else { return false }
        newAgentName = ""
        newAgentCommand = ""
        newAgentArguments = ""
        return true
    }

    /// The template the add-form describes, built rather than stored so "is this
    /// addable" and "what gets added" cannot disagree. Its `fileURL` is a placeholder:
    /// the store assigns the real one from a slug of the name when it saves.
    private var newTemplate: PromptTemplate {
        PromptTemplate(name: newTemplateName, summary: newTemplateSummary,
                       argumentHint: newTemplateHint, body: newTemplateBody,
                       fileURL: URL(fileURLWithPath: "/"))
    }

    @discardableResult
    private func addTemplate() -> Bool {
        guard newTemplate.isValid else { return false }
        promptTemplates.add(name: newTemplateName, summary: newTemplateSummary,
                            argumentHint: newTemplateHint, body: newTemplateBody)
        newTemplateName = ""
        newTemplateSummary = ""
        newTemplateHint = ""
        newTemplateBody = ""
        return true
    }

    @discardableResult
    private func addConnection() -> Bool {
        guard newConnectionIsValid, let port = Int(newPort) else { return false }
        let connection = RemoteConnection(
            id: UUID(),
            name: newName.trimmingCharacters(in: .whitespaces),
            host: newHost.trimmingCharacters(in: .whitespaces),
            port: port,
            token: newToken
        )
        remoteConnections.add(connection)
        remoteWorkspaces.sync()
        newName = ""
        newHost = ""
        newPort = "7434"
        newToken = ""
        return true
    }

    // Each server control's binding, one per control, so that which field a control is
    // on is named once and a test can commit through each and see its one key sent.
    var fastIntervalValue: Binding<Int> { serverField(.fastInterval, draft: $drafts.fastInterval) }
    var normalIntervalValue: Binding<Int> { serverField(.normalInterval, draft: $drafts.normalInterval) }
    var slowIntervalValue: Binding<Int> { serverField(.slowInterval, draft: $drafts.slowInterval) }
    var remoteEnabledValue: Binding<Bool> { serverField(.remoteEnabled, draft: $drafts.remoteEnabled) }
    var remotePortValue: Binding<Int> { serverField(.remotePort, draft: $drafts.remotePort) }
    var mcpPortValue: Binding<Int> { serverField(.mcpPort, draft: $drafts.mcpPort) }

    /// A server field's binding on the local store (`ServerSettingsEdits.field`).
    private func serverField<Value: Equatable>(_ field: ServerSettingsField<Value>,
                                               draft: Binding<SettingDraft<Value>>) -> Binding<Value> {
        ServerSettingsEdits.field(field, draft: draft, on: local, requests: requests)
    }

    private func portField(_ label: String, value: Binding<Int>) -> some View {
        NarrowFieldRow(label) {
            TextField(label, value: value, format: .number.grouping(.never))
        }
    }

    private func intervalStepper(_ label: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        Stepper(value: value, in: range, step: 5) {
            HStack {
                Text(label)
                Spacer()
                Text("\(value.wrappedValue) s").foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }
}

/// The Notifications tab: whether macOS lets this app post at all, a way to prove
/// the whole path works, and which sound it makes.
///
/// A view of its own rather than three `@ViewBuilder` properties on `SettingsView`
/// because it is the only tab with state of its own: the permission it read and the
/// verdict on the last test. Both are answers that arrive asynchronously and neither
/// is a preference, so neither belongs on the store.
struct NotificationSettings: View {
    /// The local section's store, whose `settings` part holds the notification source.
    let local: WorkspaceStore
    let requests: SectionRequests
    @Bindable var preferences: UIPreferences
    let bells: BellNotifier
    /// The `desktop-notifications` gate. Drawn on this tab because it is where
    /// somebody looks when notifications are not arriving, and being turned off in
    /// a Ghostty config file is one of the reasons they would not be.
    let desktopNotifications: DesktopNotificationSetting

    /// Nil until the first read comes back, which is a state worth drawing: "not
    /// asked yet" and "we have not looked yet" are different things to say.
    @State private var permission: NotificationPermission?
    @State private var testResult: BellNotifier.TestResult?
    /// Why the last press of the button below achieved nothing, when it did. macOS
    /// turns a request from a bundle it does not accept down in about a millisecond
    /// without showing anyone a prompt, and the state afterwards is the state
    /// before, so without this the button is indistinguishable from a dead one.
    @State private var requestFailure: String?
    /// True when the sound preview beside the picker had nothing to play. A sound
    /// macOS no longer installs is otherwise a button that does nothing, which reads
    /// as broken rather than as a sound that is gone.
    @State private var soundPreviewFailed = false
    /// The notification source's draft against the `settings` part (`SettingDraft`).
    @State private var source: SettingDraft<String>

    /// - Parameters:
    ///   - permission: what the tab starts out believing,
    ///   - testResult: what it starts out reporting, and
    ///   - requestFailure: why the last permission request achieved nothing. All
    ///     three default to the real state, which is "nothing known yet" until the
    ///     `task` below answers; only the tests pass anything else, because these
    ///     decide five of the branches drawn here and a render test that could not
    ///     set them would cover one.
    init(local: WorkspaceStore, requests: SectionRequests, preferences: UIPreferences, bells: BellNotifier,
         desktopNotifications: DesktopNotificationSetting,
         permission: NotificationPermission? = nil,
         testResult: BellNotifier.TestResult? = nil,
         requestFailure: String? = nil) {
        self.local = local
        self.requests = requests
        _preferences = Bindable(wrappedValue: preferences)
        self.bells = bells
        self.desktopNotifications = desktopNotifications
        _permission = State(initialValue: permission)
        _testResult = State(initialValue: testResult)
        _requestFailure = State(initialValue: requestFailure)
        _source = State(initialValue: SettingDraft(
            ServerSettingsContent.resolve(
                local.settings, connected: local.state == .connected).shown.notificationSource))
    }

    /// The picker's selection: the draft, read as a `NotificationSource` (a value this
    /// build does not know reads as the default), and a choice sent as its raw value.
    /// Not private, so a test can choose through it and see what is sent.
    var sourceSelection: Binding<NotificationSource> {
        let field = ServerSettingsEdits.field(.notificationSource, draft: $source, on: local, requests: requests)
        return Binding(get: { NotificationSource(stored: field.wrappedValue) },
                       set: { field.wrappedValue = $0.rawValue })
    }

    var body: some View {
        Section("System notifications") {
            HStack {
                Text("Permission")
                Spacer()
                Label(permissionTitle, systemImage: permissionIcon)
                    .foregroundStyle(permissionColour)
                    .labelStyle(.titleAndIcon)
            }
            // Only while nobody has answered. macOS shows the prompt once per
            // install, so after a denial this button would do nothing at all, and a
            // button that does nothing is worse than the sentence explaining why.
            if permission == .notAsked {
                Button("Allow notifications…") {
                    Task {
                        switch await bells.requestPermission() {
                        case .decided(let answer):
                            permission = answer
                            requestFailure = nil
                        case .failed(let reason):
                            requestFailure = reason
                            permission = await bells.permission()
                        }
                    }
                }
            }
            if let requestFailure {
                Label("macOS turned the request down: \(requestFailure)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
                Text("No prompt was shown, so this is not something you answered. It happens when macOS does not accept this copy of the app: a build whose bundle is not signed gets exactly this. Signing it, even ad hoc (`codesign --force --deep --sign - Wietty.app`), is what lets the prompt appear.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if permission == .denied {
                Text("Turn Wietty's notifications back on in System Settings › Notifications. macOS asks only once, so this app cannot ask again.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("A terminal notifies you in two ways: the bell character, which every shell rings, and the OSC 9 and OSC 777 escape sequences, which a program uses to send a message of its own. That second one is how coding agents say they are waiting on your input. Either way the terminal's row gets a 🔔 in the sidebar, and a banner is posted unless you are already looking at that terminal.")
                .font(.caption).foregroundStyle(.secondary)
            Text("A Focus mode can hold banners back even when this says Allowed. Add Wietty to the Focus's allowed apps if you want them through.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("Desktop notifications from programs") {
            Toggle("Let programs post notifications (OSC 9 and OSC 777)",
                   isOn: Binding(get: { desktopNotifications.isEnabled },
                                 set: { desktopNotifications.setEnabled($0) }))
            if desktopNotifications.overridesUserConfig {
                Label("Your own Ghostty config sets this to \(desktopNotifications.userConfigValue ? "on" : "off"). Wietty is overriding it.",
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let failure = desktopNotifications.writeFailure {
                Label("Could not save that: \(failure)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            Text("Turned off, a program asking for a notification is answered by nothing: no banner, no 🔔, and no error either. It is libghostty that enforces this, before any of the settings above are consulted, so it is the first thing to check when notifications are not arriving.")
                .font(.caption).foregroundStyle(.secondary)
            Text("This writes desktop-notifications to \(desktopNotifications.fileURL.path), which Wietty loads after your own Ghostty config so what is set here wins. Ghostty.app is not affected either way. Until you touch it your Ghostty config decides, and deleting that file goes back to that.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("Program status (OSC 7501)") {
            Picker("Program notifications come from", selection: sourceSelection) {
                ForEach(NotificationSource.allCases) { source in
                    Text(source.title).tag(source)
                }
            }
            .disabled(!ServerSettingsContent.resolve(
                local.settings, connected: local.state == .connected).acceptsChanges)
            Text("A program can also report what it is doing with OSC 7501: working, waiting on you, finished, or failed. Claude Code does from version 2.1.295. The terminal's row shows it either way, with the program's message when you hover over it.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Choose OSC 7501 to get a banner when a program starts waiting on you, finishes, or fails. A terminal that reports its status then has its OSC 9 and OSC 777 notifications dropped, because the same agent usually sends both and you would be told twice. A terminal that never reports a status keeps its OSC 9 and OSC 777 banners.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("Test notification") {
            HStack {
                Button("Send test notification") {
                    Task {
                        testResult = await bells.sendTest(sound: preferences.bellSound)
                        // The test is also the one moment permission is decided, if
                        // it had not been asked for yet.
                        permission = await bells.permission()
                    }
                }
                Spacer()
            }
            switch testResult {
            case .posted:
                Text("Posted. If no banner appeared, a Focus mode or Notification Centre is holding it back.")
                    .font(.caption).foregroundStyle(.secondary)
            case .failed(let reason):
                Label("Not posted: \(reason)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            case nil:
                Text("Posts one notification, so the whole path can be checked without waiting for a terminal to ring. It reports what happened either way: macOS refuses to ask on behalf of an app bundle that is not properly signed, without showing anyone a prompt.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }

        Section("Bell sound") {
            HStack {
                Picker("Sound", selection: $preferences.bellSound) {
                    ForEach(soundChoices) { sound in
                        Text(sound.title).tag(sound)
                    }
                }
                Button("Test") { soundPreviewFailed = !preferences.bellSound.play() }
                    .disabled(preferences.bellSound == .silent)
            }
            if soundPreviewFailed {
                Label("That sound could not be loaded. macOS may no longer install it.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            } else {
                Text("Played by every notification a terminal posts. \"Default\" is the alert sound chosen in System Settings › Sound. \"Test\" plays it here; \"Send test notification\" above is what checks that a banner carries it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        // A new selection has not failed yet, so the warning about the old one goes.
        .onChange(of: preferences.bellSound) { soundPreviewFailed = false }
        // Read on the way in rather than once per app launch: permission can be
        // granted or revoked in System Settings while Wietty runs, and this tab is
        // the one place that would then be wrong about it.
        // Both are read on the way in rather than once per launch, and for the same
        // reason: each can be changed outside this app while it runs. Permission in
        // System Settings, and `desktop-notifications` in either config file.
        .task {
            permission = await bells.permission()
            desktopNotifications.refresh()
        }
        .onChange(of: resolved) { _, content in
            if let arrived = content.arrived { source.arrive(arrived.notificationSource) }
        }
    }

    /// What the local store resolves to, which the draft follows (a reconnect with the
    /// settings the store kept is a change of this, not of `settings`).
    private var resolved: ServerSettingsContent {
        .resolve(local.settings, connected: local.state == .connected)
    }

    /// The installed sounds, plus whatever is stored if it is not among them. A
    /// macOS update that removes a sound would otherwise leave the picker showing an
    /// empty selection, which reads as a broken control rather than as a sound that
    /// is no longer there.
    private var soundChoices: [BellSound] {
        let offered = BellSound.offered
        return offered.contains(preferences.bellSound) ? offered : offered + [preferences.bellSound]
    }

    private var permissionTitle: String {
        switch permission {
        case .granted: return "Allowed"
        case .denied: return "Not allowed"
        case .notAsked: return "Not asked yet"
        case nil: return "Checking…"
        }
    }

    private var permissionIcon: String {
        switch permission {
        case .granted: return "checkmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        case .notAsked, nil: return "questionmark.circle"
        }
    }

    private var permissionColour: Color {
        switch permission {
        case .granted: return .green
        case .denied: return .red
        case .notAsked, nil: return .secondary
        }
    }
}

/// A settings row whose field is only a few characters wide: a port, and nothing
/// else so far.
///
/// A row of its own rather than a `.frame(width:)` on the field, because that is not
/// the same thing. A grouped form lays a field out as its label on the left and the
/// field on the right, and it gives up that layout for a field with a width of its
/// own: the label moves to a line above and the narrow field sits under it, left
/// aligned, out of line with every other field in the section. This keeps the row and
/// narrows only what is inside it.
///
/// Shared by `SettingsView` and `RemoteConnectionRow`, which is why it is a type at
/// file scope rather than a method on either.
private struct NarrowFieldRow<Field: View>: View {
    /// How wide a field this narrow is. One number, so the four of them cannot drift
    /// apart by a few points each.
    static var width: Double { 80 }

    let label: String
    @ViewBuilder let field: () -> Field

    init(_ label: String, @ViewBuilder field: @escaping () -> Field) {
        self.label = label
        self.field = field
    }

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            field()
                .labelsHidden()
                .frame(width: Self.width)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// One colour row: a label, an optional reset button, and a colour well.
///
/// The colour is optional and nil means "no override": the well then previews the
/// default handed in, and the reset button is hidden because there is nothing to
/// reset. Picking a colour sets it; the reset button clears it back to nil. The well
/// is `labelsHidden` with the label drawn separately so the reset button can sit
/// between them rather than after the well, where a grouped form would push it.
///
/// Shared by both colour sections (Wietty's own colours and the terminal's), which
/// is why it takes a plain `Binding<Color?>`: the app colours bind straight into the
/// store, while the terminal colours bind through `GhosttyColorSettings` so a write
/// reloads the live config.
private struct ColorSettingRow: View {
    let title: String
    let defaultColor: Color
    @Binding var color: Color?

    init(_ title: String, default defaultColor: Color, color: Binding<Color?>) {
        self.title = title
        self.defaultColor = defaultColor
        _color = color
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if color != nil {
                Button { color = nil } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help("Reset to default")
            }
            ColorPicker("", selection: Binding(get: { color ?? defaultColor },
                                               set: { color = $0 }),
                        supportsOpacity: false)
                .labelsHidden()
        }
    }
}

/// One row in the "Agents" section: a summary line with edit and delete buttons,
/// or (while editing) an inline form for name, command and default arguments.
///
/// Save hands the three fields to `onUpdate`, which answers whether the server took
/// them: the row leaves edit mode only then, and on a refusal keeps what was typed.
///
/// Internal rather than private, and its `init` takes the editing state, for the
/// same reason `NotificationSettings.init` takes a permission: the editing half is
/// never on screen on the way into the tab, so a render of the tab alone would cover
/// the reading half and look like it covered both.
struct AgentRow: View {
    let agent: Agent
    let onUpdate: @MainActor (Agent) async -> Bool
    let onDelete: () -> Void

    @State private var isEditing: Bool
    @State private var fields: AgentFields
    /// True while a Save's request is on its way, which disables Save.
    @State private var saving = false

    init(agent: Agent, isEditing: Bool = false,
         onUpdate: @escaping @MainActor (Agent) async -> Bool, onDelete: @escaping () -> Void) {
        self.agent = agent
        self.onUpdate = onUpdate
        self.onDelete = onDelete
        _isEditing = State(initialValue: isEditing)
        _fields = State(initialValue: AgentFields(agent))
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $fields.name)
                TextField("Command", text: $fields.command)
                TextField("Default Arguments", text: $fields.arguments)
                HStack {
                    Button("Cancel") { cancelEditing() }
                    Spacer()
                    Button("Save") { save() }.disabled(!fields.isValid || saving)
                }
            }
            .settingsFormBox()
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(shown.displayName)
                    // What starting it types, rather than the command and the
                    // arguments as two facts: the line is what actually runs.
                    Text(shown.launchCommand())
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: beginEditing) {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("Edit agent")
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove agent")
            }
        }
    }

    /// The agent as the reading half draws it, with the core's rules for its name and
    /// its line.
    private var shown: AgentDefinition {
        AgentDefinition(id: agent.id, name: agent.name, command: agent.command,
                        defaultArguments: agent.defaultArguments)
    }

    /// The editor opens on the agent as the state has it now, not on what it held when
    /// the row was made or last edited: Save sends all three fields, so a stale field
    /// would overwrite a change made meanwhile.
    private func beginEditing() {
        fields = AgentFields(agent)
        isEditing = true
    }

    private func cancelEditing() {
        fields = AgentFields(agent)
        isEditing = false
    }

    private func save() {
        guard fields.isValid, !saving else { return }
        saving = true
        let sent = fields.agent(id: agent.id)
        Task {
            if await onUpdate(sent) { isEditing = false }
            saving = false
        }
    }
}

/// What an agent's editor holds: the three fields, seeded from an agent. Pure, so the
/// rule that an editor opens on the current agent is testable without a render.
struct AgentFields: Equatable {
    var name: String
    var command: String
    var arguments: String

    init(_ agent: Agent) {
        name = agent.name
        command = agent.command
        arguments = agent.defaultArguments
    }

    /// The same rule as the add form's (`AgentDefinition.isValid`).
    var isValid: Bool {
        AgentDefinition(name: name, command: command, defaultArguments: arguments).isValid
    }

    /// The agent `agent.update` is sent with: the id it started from and every field,
    /// so an edit replaces that entry rather than adding a second one.
    func agent(id: UUID) -> Agent {
        Agent(id: id, name: name, command: command, defaultArguments: arguments)
    }
}

/// One row in the "Prompt templates" section: a summary line with edit and delete
/// buttons, or (while editing) an inline form for name, description, argument hint and
/// the body. The multi-field sibling of `AgentRow`, with a text editor for the body.
///
/// Internal rather than private, and its `init` takes the editing state, for the same
/// reason `AgentRow`'s does: the editing half is never on screen on the way into the
/// tab, so a render of the tab alone would cover the reading half and look like it
/// covered both.
struct PromptTemplateRow: View {
    let template: PromptTemplate
    let onUpdate: (PromptTemplate) -> Void
    let onDelete: () -> Void

    @State private var isEditing: Bool
    @State private var name: String
    @State private var summary: String
    @State private var hint: String
    @State private var bodyText: String

    init(template: PromptTemplate, isEditing: Bool = false,
         onUpdate: @escaping (PromptTemplate) -> Void, onDelete: @escaping () -> Void) {
        self.template = template
        self.onUpdate = onUpdate
        self.onDelete = onDelete
        _isEditing = State(initialValue: isEditing)
        _name = State(initialValue: template.name)
        _summary = State(initialValue: template.summary)
        _hint = State(initialValue: template.argumentHint)
        _bodyText = State(initialValue: template.body)
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $name)
                TextField("Description", text: $summary)
                TextField("Argument hint", text: $hint)
                PromptBodyEditor(text: $bodyText)
                HStack {
                    Button("Cancel") { cancelEditing() }
                    Spacer()
                    Button("Save") { save() }.disabled(!edited.isValid)
                }
            }
            .settingsFormBox()
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(template.displayName)
                    // The description if there is one, otherwise the argument hint, so
                    // the row says something about the template rather than repeating
                    // its name.
                    if let caption = summaryCaption {
                        Text(caption).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(action: { isEditing = true }) {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("Edit template")
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove template")
            }
        }
    }

    private var summaryCaption: String? {
        if !template.summary.isEmpty { return template.summary }
        if !template.argumentHint.isEmpty { return template.argumentHint }
        return nil
    }

    /// The template the fields describe, keeping the file URL: an edit replaces the
    /// file it came from rather than writing a second.
    private var edited: PromptTemplate {
        PromptTemplate(name: name, summary: summary, argumentHint: hint, body: bodyText,
                       fileURL: template.fileURL)
    }

    private func cancelEditing() {
        name = template.name
        summary = template.summary
        hint = template.argumentHint
        bodyText = template.body
        isEditing = false
    }

    private func save() {
        guard edited.isValid else { return }
        onUpdate(edited)
        isEditing = false
    }
}

/// The multi-line field for a template's body. A `TextEditor` rather than a
/// `TextField`, because a prompt is paragraphs, not a line. It carries its own border
/// and height: the grouped form's `.roundedBorder` field style reaches `TextField` and
/// `SecureField` but not `TextEditor`, which would otherwise draw as borderless text
/// with no sign it can be typed into.
private struct PromptBodyEditor: View {
    @Binding var text: String

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .frame(minHeight: 90)
            .padding(4)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor))
            )
    }
}

/// One row in the "Remote connections" section: a summary line with edit and
/// delete buttons, or (while editing) an inline form for name/host/port/token.
private struct RemoteConnectionRow: View {
    let connection: RemoteConnection
    let onUpdate: (RemoteConnection) -> Void
    let onDelete: () -> Void

    @State private var isEditing = false
    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var token: String

    init(connection: RemoteConnection, onUpdate: @escaping (RemoteConnection) -> Void, onDelete: @escaping () -> Void) {
        self.connection = connection
        self.onUpdate = onUpdate
        self.onDelete = onDelete
        _name = State(initialValue: connection.name)
        _host = State(initialValue: connection.host)
        _port = State(initialValue: String(connection.port))
        _token = State(initialValue: connection.token)
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $name)
                TextField("Host", text: $host)
                NarrowFieldRow("Port") { TextField("Port", text: $port) }
                SecureField("Token", text: $token)
                HStack {
                    Button("Cancel") { cancelEditing() }
                    Spacer()
                    Button("Save") { save() }.disabled(!isValid)
                }
            }
            .settingsFormBox()
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.name)
                    Text("\(connection.host):\(connection.port)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: { isEditing = true }) {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("Edit connection")
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove connection")
            }
        }
    }

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !host.trimmingCharacters(in: .whitespaces).isEmpty
            && Int(port) != nil
    }

    private func cancelEditing() {
        name = connection.name
        host = connection.host
        port = String(connection.port)
        token = connection.token
        isEditing = false
    }

    private func save() {
        guard let portValue = Int(port) else { return }
        onUpdate(RemoteConnection(
            id: connection.id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            port: portValue,
            token: token
        ))
        isEditing = false
    }
}
