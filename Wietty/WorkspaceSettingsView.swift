import SwiftUI
import WiettyCore
import WiettyShared

/// One workspace's own page, reached from "Edit workspace…" in its card's menu and
/// drawn in the main window's pane, the way the app's settings are. The same page for a
/// workspace of this Mac and of another: it reads its section's store and asks that
/// store for every edit.
///
/// The page edits the workspace's `wietty.json`: its shell init prelude, agents,
/// terminals, processes, tests and checks, as the section's `config` part carries them.
/// What it draws is `content` (`WorkspaceSettingsContent.resolve`): the editors, or in
/// their place Enable config sync while there is no file, the lines that wait for
/// approval with Allow, or the error of a file that cannot be read. The workspace's
/// group is not here: the card's Group submenu sets it.
///
/// Every edit is a request on the store (`ConfigEdits`). The serving Mac writes the file
/// and agrees to the lines it now runs: typing a command here is the consent the
/// approval sheet would otherwise ask for. A refusal is the section's banner, also drawn
/// on top of this page (`banner`), and a save that was refused keeps its row in edit
/// mode. Nothing is changed ahead of the answer: the state that follows draws it.
///
/// Only `ConfigReconcile.defaultAgentType` is read of `WiettyCore`, which is pure.
struct WorkspaceSettingsView: View {
    static let shellInitSectionTitle = "Shell init"
    static let agentsSectionTitle = "Agents"
    static let terminalsSectionTitle = "Terminals"
    static let processesSectionTitle = "Processes"
    static let testsSectionTitle = "Tests"
    static let checksSectionTitle = "Checks"
    /// The button shown when sync is off, and the same wording as the card menu's
    /// item so the two read as the one action.
    static let enableSyncTitle = "Enable config sync"
    /// The button under the lines that wait for approval. An ordinary button, not the
    /// default one, as in the approval sheet: Return must not approve lines nobody read.
    static let allowTitle = "Allow"
    static let removedTitle = "Workspace removed"

    /// The store of the page's section, or nil for a section that is gone.
    let store: WorkspaceStore?
    let address: WorkspaceAddress
    /// The page's requests on `store`, or nil with it.
    let edits: ConfigEdits?
    /// The section's banner: the last refusal, in the server's words.
    let banner: String?

    /// Bumped when a row's drag ended where no list saw it: dropped on the page but on
    /// no row, or on the other list. Every list drops its dragged order then.
    @State private var dragEnds = 0
    /// Bumped with every state the page draws, so a list can drop a dragged order the
    /// drag left behind (`RowDragEnd.endsOnState`).
    @State private var stateMark = 0

    /// What the page draws, read from the store each time the body is.
    var content: WorkspaceSettingsContent {
        guard let store, edits != nil else { return .removed }
        return .resolve(workspace: store.workspaces.first { $0.id == address.workspace },
                        entry: store.config(of: address.workspace))
    }

    var body: some View {
        let shown = content
        if let edits, shown != .removed {
            Form {
                if let banner {
                    Section {
                        Label(banner, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
                switch shown {
                case let .pending(lines): pendingSection(lines, edits: edits)
                case let .unreadable(error): unreadableSection(error)
                case .syncOff: syncOffSection(edits: edits)
                case let .editors(entry, rows):
                    WorkspaceConfigEditors(entry: entry, rows: rows, edits: edits, dragEnds: dragEnds,
                                           stateMark: stateMark, endDrags: { dragEnds += 1 })
                case .removed: EmptyView()
                }
            }
            .formStyle(.grouped)
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A row dropped on the page but on no row (a header, a caption, past the
            // list): refused, so nothing is sent, and the dragged order goes.
            .onDrop(of: [.text], isTargeted: nil) { _ in
                dragEnds += 1
                return false
            }
            .onChange(of: shown) { stateMark += 1 }
        } else {
            // The frame between a removal and the router taking the page away
            // (`PaneRouter.workspacesChanged`), the way the pane's "Connection removed"
            // placeholder covers its own.
            ContentUnavailableView(Self.removedTitle, systemImage: "folder.badge.minus")
        }
    }

    // MARK: In place of the editors

    @ViewBuilder private func syncOffSection(edits: ConfigEdits) -> some View {
        Section("Config file") {
            caption("This workspace has no wietty.json yet, so there is nothing to edit "
                    + "below. Turn config sync on to write one from the workspace's "
                    + "current terminals and agents; then its shell init, agents, "
                    + "terminals, processes, tests and checks can be edited here.")
            Button(Self.enableSyncTitle) { edits.enableSync() }
        }
    }

    /// The lines drawn as the approval sheet draws them, and Allow with exactly those.
    @ViewBuilder private func pendingSection(_ lines: [String], edits: ConfigEdits) -> some View {
        Section("Waits for approval") {
            caption("This folder's wietty.json asks to run the lines below. They run in the "
                    + "folder, as you, and some can start without being clicked. Nothing in "
                    + "the file is applied or can be edited here until they are allowed.")
            ConfigApprovalLines(lines: lines)
            HStack {
                Spacer()
                Button(Self.allowTitle) { edits.approve(lines) }
            }
        }
    }

    @ViewBuilder private func unreadableSection(_ error: String) -> some View {
        Section("Config file") {
            caption("This workspace's wietty.json cannot be read, so nothing in it can be "
                    + "edited here. Fix the file on disk, and the editors come back once it reads.")
            Text(error)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

// MARK: - The editors

/// The page's sections while sync is on and nothing waits: one per part of the file,
/// each row an edit of its own on the section's store.
struct WorkspaceConfigEditors: View {
    let entry: WorkspaceConfigState
    /// The workspace's rows, for whether an agent row has a session.
    let rows: [TerminalRow]
    let edits: ConfigEdits
    /// See `ReorderableForEach`'s `ends` and `stateMark`; `endDrags` bumps `dragEnds`.
    var dragEnds = 0
    var stateMark = 0
    var endDrags: () -> Void = {}

    private func hasSession(_ row: UUID) -> Bool {
        rows.first { $0.id == row }.map { !$0.session.isEmpty } ?? false
    }

    /// A drop of a dragged row, as the one move the wire knows: from where the row is
    /// in the state to where it was dropped (`ConfigDraft.drop`), or nothing.
    private func drop(_ row: UUID, dropped: [UUID], current: [UUID]) async {
        guard let to = ConfigDraft.drop(row, dropped: dropped, state: current) else { return }
        _ = await edits.moveRow(row, to)
    }

    var body: some View {
        Section(WorkspaceSettingsView.shellInitSectionTitle) {
            ShellInitEditor(lines: entry.shellInit) { await edits.setShellInit($0) }
            caption("Shell lines run before every process and test command, in the same "
                    + "shell as the command. One line each. Use it for setup the "
                    + "environment map cannot express, such as sourcing a script.")
        }

        ListSettingsSection(title: WorkspaceSettingsView.agentsSectionTitle, isEmpty: entry.agents.isEmpty) {
            ReorderableForEach(items: entry.agents, ends: dragEnds, stateMark: stateMark, onForeignDrop: endDrags,
                               onDrop: drop) { definition in
                AgentConfigRow(definition: definition, hasSession: hasSession(definition.row),
                               onSave: { slot, type, prefix, fixedNaming in
                                   await edits.updateRow(definition.row, slot, type, prefix, fixedNaming)
                               },
                               onDelete: { edits.removeRow(definition.row) })
            }
        } addForm: { collapse in
            AddAgentForm(onAdd: { slot, type, prefix, fixedNaming in
                await edits.addRow(.agent, slot, type, prefix, fixedNaming)
            }, onAdded: collapse)
        } footer: {
            caption("Agent rows to lay out, in order. Type is the line the row runs "
                    + "(claude by default). A row that is open keeps the line it started "
                    + "with; close it to change what it runs.")
        }

        ListSettingsSection(title: WorkspaceSettingsView.terminalsSectionTitle, isEmpty: entry.terminals.isEmpty) {
            ReorderableForEach(items: entry.terminals, ends: dragEnds, stateMark: stateMark, onForeignDrop: endDrags,
                               onDrop: drop) { definition in
                TerminalConfigRow(definition: definition,
                                  onSave: { slot in await edits.updateRow(definition.row, slot, nil, nil, nil) },
                                  onDelete: { edits.removeRow(definition.row) })
            }
        } addForm: { collapse in
            AddTerminalForm(onAdd: { slot in await edits.addRow(.terminal, slot, nil, nil, nil) }, onAdded: collapse)
        } footer: {
            caption("Terminal rows to open, in order. Each is just a label.")
        }

        ListSettingsSection(title: WorkspaceSettingsView.processesSectionTitle, isEmpty: entry.processes.isEmpty) {
            ForEach(entry.processes) { definition in
                ProcessConfigRow(name: definition.name, value: definition.value,
                                 onSave: { original, name, value in await edits.setItem(name, original, .process(value)) },
                                 onDelete: { edits.removeItem(.process, definition.name) })
            }
        } addForm: { collapse in
            AddProcessForm(onAdd: { name, value in await edits.setItem(name, nil, .process(value)) }, onAdded: collapse)
        } footer: {
            caption("Supervised processes, run by the app in the workspace folder. "
                    + "A long-running process is watched in the foreground; a daemon "
                    + "starts and detaches; a short-running one runs once.")
        }

        ListSettingsSection(title: WorkspaceSettingsView.testsSectionTitle, isEmpty: entry.tests.isEmpty) {
            ForEach(entry.tests) { definition in
                TestConfigRow(name: definition.name, value: definition.value,
                              onSave: { original, name, value in await edits.setItem(name, original, .test(value)) },
                              onDelete: { edits.removeItem(.test, definition.name) })
            }
        } addForm: { collapse in
            AddTestForm(onAdd: { name, value in await edits.setItem(name, nil, .test(value)) }, onAdded: collapse)
        } footer: {
            caption("Run-to-completion checks. Exit code 0 passes, anything else fails. "
                    + "They show as the row of buttons on the workspace card.")
        }

        ListSettingsSection(title: WorkspaceSettingsView.checksSectionTitle, isEmpty: entry.checks.isEmpty) {
            ForEach(entry.checks) { definition in
                CheckConfigRow(name: definition.name, value: definition.value,
                               onSave: { original, name, value in await edits.setItem(name, original, .check(value)) },
                               onDelete: { edits.removeItem(.check, definition.name) })
            }
        } addForm: { collapse in
            AddCheckForm(onAdd: { name, value in await edits.setItem(name, nil, .check(value)) }, onAdded: collapse)
        } footer: {
            caption("Freshness checks, run on the poll tick in the workspace folder. A "
                    + "non-zero exit means the check needs attention and lights the red "
                    + "marker on the card; the message is what the card tells you to do.")
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

// MARK: - Shared pieces

/// A bordered multi-line editor, the sibling of Settings' `PromptBodyEditor`: the
/// grouped form's `.roundedBorder` field style reaches `TextField` but not
/// `TextEditor`, which would otherwise draw as borderless text with no sign it can
/// be typed into.
struct ConfigTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 60

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .frame(minHeight: minHeight)
            .padding(4)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
    }
}

/// Cancel and Save under a row's inline form. Save waits for its answer: it is
/// disabled, with a spinner beside it, until the server has said yes or no.
struct ConfigEditButtons: View {
    let canSave: Bool
    let saving: Bool
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        HStack {
            Button("Cancel", action: onCancel)
            Spacer()
            if saving { ProgressView().controlSize(.small) }
            Button("Save", action: onSave).disabled(!canSave || saving)
        }
    }
}

/// The kinds of process the file knows, as it writes them.
enum ConfigProcessKinds {
    static let all = ["long_running", "daemon", "short_running"]
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespaces).isEmpty }
}

// MARK: - Shell init

/// The workspace wide `shell_init`, edited as a block of lines. A draft that only
/// commits on Save, rather than rewriting the file on every keystroke; Save and Revert
/// appear once the draft differs from what is stored. A draft nobody edited follows the
/// lines that arrive (`ConfigDraft.next`); an edited one is kept.
struct ShellInitEditor: View {
    let lines: [String]
    let onSave: ([String]) async -> Bool

    @State private var draft: String
    @State private var saving = false

    init(lines: [String], onSave: @escaping ([String]) async -> Bool) {
        self.lines = lines
        self.onSave = onSave
        _draft = State(initialValue: ConfigFieldText.fromLines(lines))
    }

    private var dirty: Bool { ConfigFieldText.toLines(draft) != lines }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ConfigTextEditor(text: $draft)
            if dirty {
                HStack {
                    Button("Revert") { draft = ConfigFieldText.fromLines(lines) }
                    Spacer()
                    if saving { ProgressView().controlSize(.small) }
                    Button("Save") { save() }.disabled(saving)
                }
            }
        }
        .onChange(of: lines) { shown, arrived in
            let typed = ConfigFieldText.toLines(draft)
            let next = ConfigDraft.next(draft: typed, shown: shown, arrived: arrived)
            if next != typed { draft = ConfigFieldText.fromLines(next) }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            _ = await onSave(ConfigFieldText.toLines(draft))
            saving = false
        }
    }
}

// MARK: - Agent rows

/// What an agent row's form holds while it is edited.
struct AgentDraft: Equatable {
    var slot: String
    var type: String
    var prefix: String
    var fixedNaming: Bool

    init(slot: String, type: String, prefix: String, fixedNaming: Bool) {
        self.slot = slot
        self.type = type
        self.prefix = prefix
        self.fixedNaming = fixedNaming
    }

    init(_ definition: AgentRowDefinition) {
        self.init(slot: definition.slot, type: definition.type, prefix: definition.prefix,
                  fixedNaming: definition.fixedNaming)
    }

    /// The type sent: an empty field is the default line, as the add form reads it.
    var sentType: String { type.isBlank ? ConfigReconcile.defaultAgentType : type }
}

/// One agent row: a summary with edit and delete buttons, or an inline form for its
/// slot, the line it runs, a name prefix and the fixed naming flag. `init` takes the
/// editing state so a render of the section covers the editing half too.
///
/// The form starts from the row's values when the pencil is pressed, and keeps what is
/// typed while it is open, whatever state arrives. Save sends every field as it is
/// shown, a cleared prefix as an empty one.
struct AgentConfigRow: View {
    let definition: AgentRowDefinition
    /// The row is open: it keeps the line it started with, so its type cannot be edited.
    let hasSession: Bool
    /// slot, type, prefix, fixedNaming -> accepted. False keeps the row editing; the
    /// reason is the section's banner.
    let onSave: (String, String, String, Bool) async -> Bool
    let onDelete: () -> Void

    @State private var isEditing: Bool
    @State private var draft: AgentDraft
    @State private var saving = false

    init(definition: AgentRowDefinition, hasSession: Bool, isEditing: Bool = false,
         onSave: @escaping (String, String, String, Bool) async -> Bool, onDelete: @escaping () -> Void) {
        self.definition = definition
        self.hasSession = hasSession
        self.onSave = onSave
        self.onDelete = onDelete
        _isEditing = State(initialValue: isEditing)
        _draft = State(initialValue: AgentDraft(definition))
    }

    /// The name the row shows: its slot, behind its prefix.
    private var shownName: String {
        let prefix = definition.prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? definition.slot : "\(prefix) \(definition.slot)"
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Slot", text: $draft.slot)
                TextField("Type (the line it runs)", text: $draft.type)
                    .disabled(hasSession)
                if hasSession {
                    Text("This row is open, so it keeps the line it started with. "
                         + "Close it to change the type.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("Prefix", text: $draft.prefix)
                Toggle("Fixed naming", isOn: $draft.fixedNaming)
                ConfigEditButtons(canSave: !draft.slot.isBlank, saving: saving,
                                  onCancel: { isEditing = false }, onSave: save)
            }
            .settingsFormBox()
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(shownName)
                    Text(definition.type).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    draft = AgentDraft(definition)
                    isEditing = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Edit agent row")
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Remove agent row")
            }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        let sent = draft
        Task {
            if await onSave(sent.slot, sent.sentType, sent.prefix, sent.fixedNaming) { isEditing = false }
            saving = false
        }
    }
}

/// The add form under the agent list: slot, type, prefix and the fixed naming flag.
/// Its own state, cleared on a successful add.
struct AddAgentForm: View {
    let onAdd: (String, String, String, Bool) async -> Bool
    var onAdded: () -> Void = {}

    @State private var draft = AgentDraft(slot: "", type: ConfigReconcile.defaultAgentType, prefix: "",
                                          fixedNaming: false)
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Slot", text: $draft.slot)
            TextField("Type (the line it runs)", text: $draft.type)
            TextField("Prefix", text: $draft.prefix)
            Toggle("Fixed naming", isOn: $draft.fixedNaming)
            HStack {
                Spacer()
                if adding { ProgressView().controlSize(.small) }
                Button("Add agent row") { add() }
                    .disabled(draft.slot.isBlank || adding)
            }
        }
    }

    private func add() {
        guard !adding else { return }
        adding = true
        let sent = draft
        Task {
            if await onAdd(sent.slot, sent.sentType, sent.prefix, sent.fixedNaming) {
                draft = AgentDraft(slot: "", type: ConfigReconcile.defaultAgentType, prefix: "", fixedNaming: false)
                onAdded()
            }
            adding = false
        }
    }
}

// MARK: - Terminal rows

/// One terminal row: just a label. A summary with edit and delete, or an inline
/// field for the label.
struct TerminalConfigRow: View {
    let definition: TerminalRowDefinition
    let onSave: (String) async -> Bool
    let onDelete: () -> Void

    @State private var isEditing: Bool
    @State private var slot: String
    @State private var saving = false

    init(definition: TerminalRowDefinition, isEditing: Bool = false,
         onSave: @escaping (String) async -> Bool, onDelete: @escaping () -> Void) {
        self.definition = definition
        self.onSave = onSave
        self.onDelete = onDelete
        _isEditing = State(initialValue: isEditing)
        _slot = State(initialValue: definition.slot)
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Label", text: $slot)
                ConfigEditButtons(canSave: !slot.isBlank, saving: saving,
                                  onCancel: { isEditing = false }, onSave: save)
            }
            .settingsFormBox()
        } else {
            HStack {
                Text(definition.slot)
                Spacer()
                Button {
                    slot = definition.slot
                    isEditing = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Rename terminal row")
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Remove terminal row")
            }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        let sent = slot
        Task {
            if await onSave(sent) { isEditing = false }
            saving = false
        }
    }
}

/// The add form under the terminal list: one label field.
struct AddTerminalForm: View {
    let onAdd: (String) async -> Bool
    var onAdded: () -> Void = {}
    @State private var slot = ""
    @State private var adding = false

    var body: some View {
        HStack {
            TextField("Label", text: $slot)
            if adding { ProgressView().controlSize(.small) }
            Button("Add terminal row") { add() }
                .disabled(slot.isBlank || adding)
        }
    }

    private func add() {
        guard !adding else { return }
        adding = true
        let sent = slot
        Task {
            if await onAdd(sent) { slot = ""; onAdded() }
            adding = false
        }
    }
}

// MARK: - Process rows

/// What a process row's form holds while it is edited: every field of a definition, the
/// arrays (`shell_init`, `restart_when_changed`) and the `env` map as text, one entry
/// per line.
struct ProcessDraft: Equatable {
    var name: String
    var command: String
    var kind: String
    var stop: String
    var status: String
    var autoStart: Bool
    var autoRestart: Bool
    var allowEmptyVars: Bool
    var envText: String
    var restartText: String
    var shellInitText: String

    init(name: String, value: ProcessValue) {
        self.name = name
        command = value.command
        kind = value.kind
        stop = value.stop ?? ""
        status = value.status ?? ""
        autoStart = value.autoStart
        autoRestart = value.autoRestart
        allowEmptyVars = value.allowEmptyVars
        envText = ConfigFieldText.fromEnv(value.env)
        restartText = ConfigFieldText.fromLines(value.restartWhenChanged)
        shellInitText = ConfigFieldText.fromLines(value.shellInit)
    }

    var valid: Bool { !name.isBlank && !command.isBlank }

    /// The definition sent. A blank stop or status is none.
    var value: ProcessValue {
        ProcessValue(command: command, kind: kind,
                     stop: stop.isBlank ? nil : stop,
                     status: status.isBlank ? nil : status,
                     autoStart: autoStart, autoRestart: autoRestart,
                     restartWhenChanged: ConfigFieldText.toLines(restartText),
                     env: ConfigFieldText.toEnv(envText),
                     allowEmptyVars: allowEmptyVars,
                     shellInit: ConfigFieldText.toLines(shellInitText))
    }
}

/// One process row: a summary with edit and delete buttons, or an inline form for
/// every field a process definition carries. The form starts from the row's values when
/// the pencil is pressed and keeps what is typed while it is open. A row renamed
/// elsewhere leaves the list, with its form: the list is keyed by name.
struct ProcessConfigRow: View {
    let name: String
    let value: ProcessValue
    /// originalName, name, value -> accepted. False keeps the row editing.
    let onSave: (String, String, ProcessValue) async -> Bool
    let onDelete: () -> Void

    @State private var isEditing: Bool
    @State private var draft: ProcessDraft
    @State private var saving = false

    init(name: String, value: ProcessValue, isEditing: Bool = false,
         onSave: @escaping (String, String, ProcessValue) async -> Bool, onDelete: @escaping () -> Void) {
        self.name = name
        self.value = value
        self.onSave = onSave
        self.onDelete = onDelete
        _isEditing = State(initialValue: isEditing)
        _draft = State(initialValue: ProcessDraft(name: name, value: value))
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $draft.name)
                TextField("Command", text: $draft.command)
                Picker("Kind", selection: $draft.kind) {
                    ForEach(ConfigProcessKinds.all, id: \.self) { Text($0).tag($0) }
                }
                TextField("Stop command (optional)", text: $draft.stop)
                TextField("Status probe (daemon, optional)", text: $draft.status)
                Toggle("Auto start", isOn: $draft.autoStart)
                Toggle("Auto restart", isOn: $draft.autoRestart)
                Toggle("Allow empty variables", isOn: $draft.allowEmptyVars)
                fieldLabel("Environment (KEY=VALUE per line)")
                ConfigTextEditor(text: $draft.envText)
                fieldLabel("Restart when changed (path per line)")
                ConfigTextEditor(text: $draft.restartText)
                fieldLabel("Shell init (line per entry)")
                ConfigTextEditor(text: $draft.shellInitText)
                ConfigEditButtons(canSave: draft.valid, saving: saving,
                                  onCancel: { isEditing = false }, onSave: save)
            }
            .settingsFormBox()
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(value.command).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(value.kind).font(.caption).foregroundStyle(.secondary)
                Button {
                    draft = ProcessDraft(name: name, value: value)
                    isEditing = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Edit process")
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Remove process")
            }
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func save() {
        guard draft.valid, !saving else { return }
        saving = true
        let sent = draft
        Task {
            if await onSave(name, sent.name, sent.value) { isEditing = false }
            saving = false
        }
    }
}

/// The add form under the process list: name, command, and the kind. The rest of a
/// process's fields are left at their defaults and refined by editing the row, so
/// the add form stays short.
struct AddProcessForm: View {
    let onAdd: (String, ProcessValue) async -> Bool
    var onAdded: () -> Void = {}

    @State private var name = ""
    @State private var command = ""
    @State private var kind = ConfigProcessKinds.all[0]
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Name", text: $name)
            TextField("Command", text: $command)
            Picker("Kind", selection: $kind) {
                ForEach(ConfigProcessKinds.all, id: \.self) { Text($0).tag($0) }
            }
            HStack {
                Spacer()
                if adding { ProgressView().controlSize(.small) }
                Button("Add process") { add() }
                    .disabled(name.isBlank || command.isBlank || adding)
            }
        }
    }

    private func add() {
        guard !adding else { return }
        adding = true
        let sent = (name, ProcessValue(command: command, kind: kind))
        Task {
            if await onAdd(sent.0, sent.1) {
                name = ""; command = ""; kind = ConfigProcessKinds.all[0]
                onAdded()
            }
            adding = false
        }
    }
}

// MARK: - Test rows

/// What a test row's form holds while it is edited.
struct TestDraft: Equatable {
    var name: String
    var command: String
    var allowEmptyVars: Bool
    var envText: String
    var shellInitText: String

    init(name: String, value: TestValue) {
        self.name = name
        command = value.command
        allowEmptyVars = value.allowEmptyVars
        envText = ConfigFieldText.fromEnv(value.env)
        shellInitText = ConfigFieldText.fromLines(value.shellInit)
    }

    var valid: Bool { !name.isBlank && !command.isBlank }

    var value: TestValue {
        TestValue(command: command, env: ConfigFieldText.toEnv(envText),
                  allowEmptyVars: allowEmptyVars, shellInit: ConfigFieldText.toLines(shellInitText))
    }
}

/// One test row: a summary with edit and delete buttons, or an inline form for the
/// command, the empty variable flag, and the env and shell init fields (as text).
struct TestConfigRow: View {
    let name: String
    let value: TestValue
    let onSave: (String, String, TestValue) async -> Bool
    let onDelete: () -> Void

    @State private var isEditing: Bool
    @State private var draft: TestDraft
    @State private var saving = false

    init(name: String, value: TestValue, isEditing: Bool = false,
         onSave: @escaping (String, String, TestValue) async -> Bool, onDelete: @escaping () -> Void) {
        self.name = name
        self.value = value
        self.onSave = onSave
        self.onDelete = onDelete
        _isEditing = State(initialValue: isEditing)
        _draft = State(initialValue: TestDraft(name: name, value: value))
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $draft.name)
                TextField("Command", text: $draft.command)
                Toggle("Allow empty variables", isOn: $draft.allowEmptyVars)
                fieldLabel("Environment (KEY=VALUE per line)")
                ConfigTextEditor(text: $draft.envText)
                fieldLabel("Shell init (line per entry)")
                ConfigTextEditor(text: $draft.shellInitText)
                ConfigEditButtons(canSave: draft.valid, saving: saving,
                                  onCancel: { isEditing = false }, onSave: save)
            }
            .settingsFormBox()
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(value.command).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    draft = TestDraft(name: name, value: value)
                    isEditing = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Edit test")
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Remove test")
            }
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func save() {
        guard draft.valid, !saving else { return }
        saving = true
        let sent = draft
        Task {
            if await onSave(name, sent.name, sent.value) { isEditing = false }
            saving = false
        }
    }
}

/// The add form under the test list: name and command.
struct AddTestForm: View {
    let onAdd: (String, TestValue) async -> Bool
    var onAdded: () -> Void = {}

    @State private var name = ""
    @State private var command = ""
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Name", text: $name)
            TextField("Command", text: $command)
            HStack {
                Spacer()
                if adding { ProgressView().controlSize(.small) }
                Button("Add test") { add() }
                    .disabled(name.isBlank || command.isBlank || adding)
            }
        }
    }

    private func add() {
        guard !adding else { return }
        adding = true
        let sent = (name, TestValue(command: command))
        Task {
            if await onAdd(sent.0, sent.1) { name = ""; command = ""; onAdded() }
            adding = false
        }
    }
}

// MARK: - Check rows

/// What a check row's form holds while it is edited.
struct CheckDraft: Equatable {
    var name: String
    var command: String
    var message: String
    var watch: String

    init(name: String, value: CheckValue) {
        self.name = name
        command = value.command
        message = value.message
        watch = value.watch ?? ""
    }

    var valid: Bool { !name.isBlank && !command.isBlank }

    /// The definition sent. A blank watch file is none.
    var value: CheckValue {
        let watched = watch.trimmingCharacters(in: .whitespaces)
        return CheckValue(command: command, message: message.trimmingCharacters(in: .whitespaces),
                          watch: watched.isEmpty ? nil : watched)
    }
}

/// One freshness check row: a summary with edit and delete buttons, or an inline
/// form for the command and the message. The sibling of `TestConfigRow`, minus the
/// env, shell init and empty variable fields a check does not carry.
struct CheckConfigRow: View {
    let name: String
    let value: CheckValue
    let onSave: (String, String, CheckValue) async -> Bool
    let onDelete: () -> Void

    @State private var isEditing: Bool
    @State private var draft: CheckDraft
    @State private var saving = false

    init(name: String, value: CheckValue, isEditing: Bool = false,
         onSave: @escaping (String, String, CheckValue) async -> Bool, onDelete: @escaping () -> Void) {
        self.name = name
        self.value = value
        self.onSave = onSave
        self.onDelete = onDelete
        _isEditing = State(initialValue: isEditing)
        _draft = State(initialValue: CheckDraft(name: name, value: value))
    }

    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $draft.name)
                TextField("Command", text: $draft.command)
                TextField("Message (what to do when it trips)", text: $draft.message)
                TextField("Watch file (optional, re-run only when it changes)", text: $draft.watch)
                ConfigEditButtons(canSave: draft.valid, saving: saving,
                                  onCancel: { isEditing = false }, onSave: save)
            }
            .settingsFormBox()
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(value.command).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    draft = CheckDraft(name: name, value: value)
                    isEditing = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Edit check")
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Remove check")
            }
        }
    }

    private func save() {
        guard draft.valid, !saving else { return }
        saving = true
        let sent = draft
        Task {
            if await onSave(name, sent.name, sent.value) { isEditing = false }
            saving = false
        }
    }
}

/// The add form under the check list: name, command, an optional message, and an
/// optional watch file.
struct AddCheckForm: View {
    let onAdd: (String, CheckValue) async -> Bool
    var onAdded: () -> Void = {}

    @State private var draft = CheckDraft(name: "", value: CheckValue(command: ""))
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Name", text: $draft.name)
            TextField("Command", text: $draft.command)
            TextField("Message (what to do when it trips)", text: $draft.message)
            TextField("Watch file (optional, re-run only when it changes)", text: $draft.watch)
            HStack {
                Spacer()
                if adding { ProgressView().controlSize(.small) }
                Button("Add check") { add() }
                    .disabled(!draft.valid || adding)
            }
        }
    }

    private func add() {
        guard !adding else { return }
        adding = true
        let sent = draft
        Task {
            if await onAdd(sent.name, sent.value) {
                draft = CheckDraft(name: "", value: CheckValue(command: ""))
                onAdded()
            }
            adding = false
        }
    }
}
