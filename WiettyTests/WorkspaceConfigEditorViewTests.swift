import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The Edit workspace page, drawn from its section's store: in each of its states, and
/// every editor row in both its reading and editing halves, with the package's types, so
/// a wiring crash surfaces here rather than the first time it is opened, the same reason
/// `WorkspacePaneTests` renders the group picker. What each state draws is asserted
/// through `content`, which is what the body switches on.
@MainActor
@Suite struct WorkspaceConfigEditorViewTests {
    private let id = UUID()
    private let agentRow = UUID()
    private let terminalRow = UUID()

    /// Every section title is a fact about the screen, asserted rather than only
    /// visible on opening it, the convention `WorkspacePaneTests` follows.
    @Test func theSectionTitlesArePresent() {
        #expect(!WorkspaceSettingsView.shellInitSectionTitle.isEmpty)
        #expect(!WorkspaceSettingsView.agentsSectionTitle.isEmpty)
        #expect(!WorkspaceSettingsView.terminalsSectionTitle.isEmpty)
        #expect(!WorkspaceSettingsView.processesSectionTitle.isEmpty)
        #expect(!WorkspaceSettingsView.testsSectionTitle.isEmpty)
        #expect(!WorkspaceSettingsView.checksSectionTitle.isEmpty)
        #expect(!WorkspaceSettingsView.enableSyncTitle.isEmpty)
        #expect(!WorkspaceSettingsView.allowTitle.isEmpty)
        #expect(!WorkspaceSettingsView.removedTitle.isEmpty)
    }

    // MARK: the page in each state

    private var workspace: Workspace {
        Workspace(id: id, name: "demo", terminals: [
            TerminalRow(id: agentRow, session: "sess", label: "Claude 1", kind: RowKind.claude,
                        running: true, exited: false, needsAttention: false),
            TerminalRow(id: terminalRow, session: "", label: "Terminal 1", kind: RowKind.terminal,
                        running: false, exited: false, needsAttention: false),
        ])
    }

    private var full: WorkspaceConfigState {
        WorkspaceConfigState(
            workspace: id, sync: true, shellInit: ["export PATH=$HOME/bin:$PATH"],
            processes: [ProcessDefinition(name: "web", value: ProcessValue(command: "npm run dev"))],
            tests: [TestDefinition(name: "unit", value: TestValue(command: "phpunit"))],
            checks: [CheckDefinition(name: "composer", value: CheckValue(command: "check", message: "run composer install"))],
            agents: [AgentRowDefinition(row: agentRow, slot: "Claude 1")],
            terminals: [TerminalRowDefinition(row: terminalRow, slot: "Terminal 1")])
    }

    /// The page of a store with `config`, for a section of this Mac or of another.
    private func page(_ entry: WorkspaceConfigState?, workspaces: [Workspace]? = nil, banner: String? = nil,
                      in kind: EditedSection = .local) async -> (ServedStore, WorkspaceSettingsView) {
        let connection = RemoteConnection(id: UUID(), name: "Studio", host: "127.0.0.1", port: 9, token: "throwaway")
        let served = ServedStore(connection: kind == .connection ? connection : nil)
        await served.connect(workspaces ?? [workspace])
        await served.send(config: entry.map { [$0] } ?? [])
        let section: SectionSource = kind == .connection ? .connection(connection.id) : .local
        let view = WorkspaceSettingsView(
            store: served.store, address: WorkspaceAddress(section: section, workspace: id),
            edits: ConfigEdits.make(store: served.store, requests: SectionRequests(), workspace: id),
            banner: banner)
        return (served, view)
    }

    private func renders(_ view: some View, height: CGFloat = 1400) -> Bool {
        ImageRenderer(content: view.frame(width: 600, height: height)).nsImage != nil
    }

    @Test(arguments: EditedSection.allCases)
    func theEditorsRenderEverySectionFromTheStore(_ kind: EditedSection) async {
        let (served, view) = await page(full, in: kind)
        #expect(view.content == .editors(full, rows: workspace.terminals))
        #expect(renders(view))
        served.store.stop()
    }

    /// Sync on but every list empty: each section shows its add form (there is nothing
    /// to do but add the first item), the branch the section with items does not reach.
    @Test func theEditorsRenderEmptyListsWithTheirAddFormsShown() async {
        let entry = WorkspaceConfigState(workspace: id, sync: true)
        let (served, view) = await page(entry, workspaces: [Workspace(id: id, name: "demo", terminals: [])])
        #expect(view.content == .editors(entry, rows: []))
        #expect(renders(view, height: 1200))
        served.store.stop()
    }

    @Test func syncOffRendersEnableConfigSync() async {
        let (served, view) = await page(WorkspaceConfigState(workspace: id, sync: false))
        #expect(view.content == .syncOff)
        #expect(renders(view, height: 800))
        served.store.stop()
    }

    @Test func pendingLinesRenderInPlaceOfTheEditors() async {
        let (served, view) = await page(WorkspaceConfigState(workspace: id, sync: true,
                                                             pending: ["npm run dev", "phpstan analyse"]))
        #expect(view.content == .pending(["npm run dev", "phpstan analyse"]))
        #expect(renders(view, height: 800))
        served.store.stop()
    }

    @Test func anUnreadableFileRendersItsErrorAndNoEditor() async {
        let (served, view) = await page(WorkspaceConfigState(workspace: id, sync: true, error: "bad json at line 3"))
        #expect(view.content == .unreadable("bad json at line 3"))
        #expect(renders(view, height: 800))
        served.store.stop()
    }

    @Test func aWorkspaceThatLeftRendersRemoved() async {
        let (served, view) = await page(full, workspaces: [])
        #expect(view.content == .removed)
        #expect(renders(view, height: 800))
        served.store.stop()
    }

    /// A section that is gone hands the page no store: removed, not an empty page.
    @Test func noStoreRendersRemoved() {
        let view = WorkspaceSettingsView(store: nil, address: WorkspaceAddress(section: .connection(UUID()), workspace: id),
                                         edits: nil, banner: nil)
        #expect(view.content == .removed)
        #expect(renders(view, height: 800))
    }

    /// The page's banner is its section's message (`SectionRequests`), handed in by the
    /// host: a refusal of the page shows, a later success leaves it, as it leaves the
    /// section's own banner, and a dismissal in the section takes it from the page too.
    @Test func theHostHandsThePageItsSectionsBanner() async throws {
        let (served, _) = await page(full)
        let requests = SectionRequests()
        let host = WorkspaceSettingsHost(address: WorkspaceAddress(section: .local, workspace: id),
                                         management: WorkspaceManagement(store: served.store, requests: requests))
        #expect(host.page.banner == nil)
        #expect(host.page.content == .editors(full, rows: workspace.terminals))
        let edits = try #require(host.page.edits)

        async let refused = edits.setItem("web", nil, .process(ProcessValue(command: "x")))
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.invalid, message: "That name is already in use."))
        #expect(await !refused)
        #expect(host.page.banner == "That name is already in use.")

        async let saved = edits.setItem("api", nil, .process(ProcessValue(command: "x")))
        served.answer(await served.request(2))
        #expect(await saved)
        #expect(host.page.banner == "That name is already in use.")

        requests.dismiss()
        #expect(host.page.banner == nil)
        served.store.stop()
    }

    /// A section that is gone gives the host no management: the page is removed.
    @Test func aHostWithNoSectionDrawsRemoved() {
        let host = WorkspaceSettingsHost(address: WorkspaceAddress(section: .connection(UUID()), workspace: id),
                                         management: nil)
        #expect(host.page.content == .removed)
        #expect(host.page.edits == nil)
    }

    /// The page reads the store in its body: a state that arrives is what it draws next.
    @Test func thePageFollowsTheStore() async {
        let (served, view) = await page(WorkspaceConfigState(workspace: id, sync: false))
        #expect(view.content == .syncOff)
        await served.send(config: [full])
        #expect(view.content == .editors(full, rows: workspace.terminals))
        served.store.stop()
    }

    // MARK: rows in both states

    private func render(_ view: some View) -> Bool {
        ImageRenderer(content: view.frame(width: 500, height: 700)).nsImage != nil
    }

    @Test func agentRowRendersBothStates() {
        let definition = AgentRowDefinition(row: agentRow, slot: "a", type: "codex", prefix: "[p]")
        #expect(render(AgentConfigRow(definition: definition, hasSession: false,
                                      onSave: { _, _, _, _ in true }, onDelete: {})))
        #expect(render(AgentConfigRow(definition: definition, hasSession: false, isEditing: true,
                                      onSave: { _, _, _, _ in true }, onDelete: {})))
        // A running agent row disables the type field; render that branch too.
        #expect(render(AgentConfigRow(definition: definition, hasSession: true, isEditing: true,
                                      onSave: { _, _, _, _ in true }, onDelete: {})))
    }

    @Test func terminalRowRendersBothStates() {
        let definition = TerminalRowDefinition(row: terminalRow, slot: "Terminal 1")
        #expect(render(TerminalConfigRow(definition: definition, onSave: { _ in true }, onDelete: {})))
        #expect(render(TerminalConfigRow(definition: definition, isEditing: true, onSave: { _ in true }, onDelete: {})))
    }

    @Test func processRowRendersBothStates() {
        let value = ProcessValue(command: "npm run dev", kind: "daemon", stop: "pkill node",
                                 env: ["FOO": "bar"], shellInit: ["nvm use 20"])
        #expect(render(ProcessConfigRow(name: "web", value: value, onSave: { _, _, _ in true }, onDelete: {})))
        #expect(render(ProcessConfigRow(name: "web", value: value, isEditing: true,
                                        onSave: { _, _, _ in true }, onDelete: {})))
    }

    @Test func testRowRendersBothStates() {
        let value = TestValue(command: "phpunit", shellInit: ["source .venv/bin/activate"])
        #expect(render(TestConfigRow(name: "unit", value: value, onSave: { _, _, _ in true }, onDelete: {})))
        #expect(render(TestConfigRow(name: "unit", value: value, isEditing: true,
                                     onSave: { _, _, _ in true }, onDelete: {})))
    }

    @Test func checkRowRendersBothStates() {
        let value = CheckValue(command: "check-composer", message: "run composer install")
        #expect(render(CheckConfigRow(name: "composer", value: value, onSave: { _, _, _ in true }, onDelete: {})))
        #expect(render(CheckConfigRow(name: "composer", value: value, isEditing: true,
                                      onSave: { _, _, _ in true }, onDelete: {})))
    }

    @Test func addFormsShellInitEditorAndApprovalLinesRender() {
        #expect(render(AddAgentForm { _, _, _, _ in true }))
        #expect(render(AddTerminalForm { _ in true }))
        #expect(render(AddProcessForm { _, _ in true }))
        #expect(render(AddTestForm { _, _ in true }))
        #expect(render(AddCheckForm { _, _ in true }))
        #expect(render(ShellInitEditor(lines: ["export X=1"], onSave: { _ in true })))
        #expect(render(ConfigApprovalLines(lines: ["npm run dev"])))
    }
}

/// What a row's editing form turns into: the value it sends, and the value it starts from.
@Suite struct ConfigRowDraftTests {
    @Test func aProcessDraftGivesBackItsValue() {
        let value = ProcessValue(command: "npm run dev", kind: "daemon", stop: "pkill node", status: "pgrep node",
                                 autoStart: true, autoRestart: true, restartWhenChanged: ["package.json"],
                                 env: ["A": "b=c", "B": "d"], allowEmptyVars: true, shellInit: ["nvm use 20"])
        let draft = ProcessDraft(name: "web", value: value)
        #expect(draft.name == "web")
        #expect(draft.value == value)
    }

    @Test func aBlankStopAndStatusAreNone() {
        var draft = ProcessDraft(name: "web", value: ProcessValue(command: "x", stop: "s", status: "t"))
        draft.stop = "  "
        draft.status = ""
        #expect(draft.value.stop == nil)
        #expect(draft.value.status == nil)
    }

    @Test func aTestDraftGivesBackItsValue() {
        let value = TestValue(command: "phpunit", env: ["X": "1"], allowEmptyVars: true, shellInit: ["a", "b"])
        #expect(TestDraft(name: "unit", value: value).value == value)
    }

    @Test func aCheckDraftGivesBackItsValueAndABlankWatchIsNone() {
        let value = CheckValue(command: "check", message: "run it", watch: "composer.lock")
        #expect(CheckDraft(name: "c", value: value).value == value)
        var draft = CheckDraft(name: "c", value: value)
        draft.watch = " "
        #expect(draft.value.watch == nil)
    }

    @Test func anAgentDraftStartsFromTheDefinition() {
        let draft = AgentDraft(AgentRowDefinition(row: UUID(), slot: "planner", type: "codex", prefix: "[p]",
                                                  fixedNaming: true))
        #expect(draft == AgentDraft(slot: "planner", type: "codex", prefix: "[p]", fixedNaming: true))
    }

    /// An empty type is the default line, as the add form has always read it.
    @Test func anAgentDraftWithAnEmptyTypeSendsTheDefault() {
        var draft = AgentDraft(slot: "a", type: "", prefix: "", fixedNaming: false)
        #expect(draft.sentType == "claude")
        draft.type = "codex"
        #expect(draft.sentType == "codex")
    }
}
