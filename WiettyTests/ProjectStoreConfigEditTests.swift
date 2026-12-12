import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The Edit workspace page writes `wietty.json` through the store's config-editing
/// mutators. These pin what each one writes to the file, that an in-app edit never
/// re-raises the approval prompt (typing it here is the consent), and that a
/// hand-written definition keeps its minimal shape when a neighbour is edited.
@Suite(.timeLimit(.minutes(1))) @MainActor struct ProjectStoreConfigEditTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test.\(UUID().uuidString)")!
    }

    private func makeTempFolder() -> URL {
        let url = TestScratch.root
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("workspace")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store with one workspace whose `wietty.json` is `config`, already read and
    /// approved so the edit mutators start from a clean, synced state.
    private func makeStore(config: WorkspaceConfig = WorkspaceConfig(name: nil, agents: [], terminals: []))
        throws -> (ProjectStore, UUID, URL) {
        let store = ProjectStore(defaults: makeDefaults(), service: FakeTerminalService())
        let folder = makeTempFolder()
        _ = try ConfigFile.write(config, in: folder)
        try store.addProject(url: folder)
        try store.approveAllPending()
        let id = try #require(store.projects.first).id
        store.reconcileWithFile(id)
        return (store, id, folder)
    }

    /// A store whose one workspace has a file that waits for approval (a process line
    /// nobody agreed to), so edits are refused.
    private func makePendingStore() throws -> (ProjectStore, UUID, URL) {
        let store = ProjectStore(defaults: makeDefaults(), service: FakeTerminalService())
        let folder = makeTempFolder()
        _ = try ConfigFile.write(WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["web": ProcessConfig(command: "echo waiting")]
        ), in: folder)
        try store.addProject(url: folder)
        let id = try #require(store.projects.first).id
        try #require(store.pendingConfigApprovals[id] != nil)
        return (store, id, folder)
    }

    /// A store whose one workspace has a `wietty.json` that is not JSON.
    private func makeUnreadableStore() throws -> (ProjectStore, UUID, URL) {
        let store = ProjectStore(defaults: makeDefaults(), service: FakeTerminalService())
        let folder = makeTempFolder()
        try Data("{ this is not json".utf8).write(to: ConfigFile.url(in: folder))
        try store.addProject(url: folder)
        let id = try #require(store.projects.first).id
        try #require(store.configReadErrors[id] != nil)
        return (store, id, folder)
    }

    /// A store whose one workspace has no file: sync is off.
    private func makeSyncOffStore() throws -> (ProjectStore, UUID, URL) {
        let store = ProjectStore(defaults: makeDefaults(), service: FakeTerminalService())
        let folder = makeTempFolder()
        try store.addProject(url: folder)
        let id = try #require(store.projects.first).id
        try #require(!store.configSyncEnabled.contains(id))
        return (store, id, folder)
    }

    /// Every mutator of the page and the two methods of the channel, each called with
    /// arguments that would succeed on a healthy workspace (a row id that is not there
    /// matters only when the guard lets the call through).
    private func everyEdit(row: UUID = UUID())
        -> [(name: String, call: (ProjectStore, UUID) throws -> Void)] {
        [
            ("setShellInit", { try $0.setShellInit(["echo hi"], for: $1) }),
            ("addProcess", { try $0.addProcess(name: "p", config: ProcessConfig(command: "a"), for: $1) }),
            ("updateProcess", { try $0.updateProcess(originalName: "p", name: "q", config: ProcessConfig(command: "a"), for: $1) }),
            ("removeProcess", { try $0.removeProcess(name: "p", for: $1) }),
            ("addTest", { try $0.addTest(name: "t", config: TestConfig(command: "a"), for: $1) }),
            ("updateTest", { try $0.updateTest(originalName: "t", name: "u", config: TestConfig(command: "a"), for: $1) }),
            ("removeTest", { try $0.removeTest(name: "t", for: $1) }),
            ("addCheck", { try $0.addCheck(name: "c", config: CheckConfig(command: "a"), for: $1) }),
            ("updateCheck", { try $0.updateCheck(originalName: "c", name: "d", config: CheckConfig(command: "a"), for: $1) }),
            ("removeCheck", { try $0.removeCheck(name: "c", for: $1) }),
            ("addAgentRow", { try $0.addAgentRow(slot: "a", type: "claude", for: $1) }),
            ("addTerminalRow", { try $0.addTerminalRow(slot: "t", for: $1) }),
            ("updateConfigRow", { try $0.updateConfigRow(row, slot: "s", type: "claude", prefix: "", fixedNaming: false, for: $1) }),
            ("removeConfigRow", { try $0.removeConfigRow(row, for: $1) }),
            ("moveConfigRow", { try $0.moveConfigRow(row, to: 0, for: $1) }),
        ]
    }

    private func expect(_ expected: ConfigEditError, _ name: String, sourceLocation: SourceLocation = #_sourceLocation,
                        _ call: () throws -> Void) {
        do {
            try call()
            Issue.record("\(name) did not throw, expected \(expected)", sourceLocation: sourceLocation)
        } catch {
            #expect(error as? ConfigEditError == expected, "\(name) threw \(error)", sourceLocation: sourceLocation)
        }
    }

    // MARK: the guard

    @Test func everyEditThrowsSyncOffOnAWorkspaceWithNoFile() throws {
        let (store, id, folder) = try makeSyncOffStore()
        let before = store.projects
        for edit in everyEdit() { expect(.syncOff, edit.name) { try edit.call(store, id) } }
        #expect(store.projects == before)
        #expect(!ConfigFile.exists(in: folder))
    }

    @Test func everyEditThrowsApprovalPendingAndLeavesTheFileAlone() throws {
        let (store, id, folder) = try makePendingStore()
        let bytes = ConfigFile.rawData(in: folder)
        let before = store.projects
        for edit in everyEdit() { expect(.approvalPending, edit.name) { try edit.call(store, id) } }
        #expect(ConfigFile.rawData(in: folder) == bytes)
        #expect(store.projects == before)
    }

    @Test func everyEditThrowsUnreadableAndLeavesTheFileAlone() throws {
        let (store, id, folder) = try makeUnreadableStore()
        let bytes = ConfigFile.rawData(in: folder)
        let before = store.projects
        for edit in everyEdit() { expect(.unreadable, edit.name) { try edit.call(store, id) } }
        #expect(ConfigFile.rawData(in: folder) == bytes)
        #expect(store.projects == before)
    }

    @Test func everyEditThrowsUnknownWorkspaceForARandomId() throws {
        let (store, _, _) = try makeStore()
        for edit in everyEdit() { expect(.unknownWorkspace, edit.name) { try edit.call(store, UUID()) } }
    }

    // MARK: refusals of names and slots

    @Test func emptyNamesAreRefused() throws {
        let (store, id, folder) = try makeStore()
        let empty = store.projects
        let emptyBytes = ConfigFile.rawData(in: folder)
        expect(.emptyName, "addProcess") { try store.addProcess(name: "  ", config: ProcessConfig(command: "a"), for: id) }
        expect(.emptyName, "addTest") { try store.addTest(name: "", config: TestConfig(command: "a"), for: id) }
        expect(.emptyName, "addCheck") { try store.addCheck(name: " ", config: CheckConfig(command: "a"), for: id) }
        #expect(store.projects == empty)
        #expect(ConfigFile.rawData(in: folder) == emptyBytes)
        try store.addProcess(name: "p", config: ProcessConfig(command: "a"), for: id)
        try store.addTest(name: "t", config: TestConfig(command: "a"), for: id)
        try store.addCheck(name: "c", config: CheckConfig(command: "a"), for: id)
        let before = store.projects
        let bytes = ConfigFile.rawData(in: folder)
        expect(.emptyName, "updateProcess") { try store.updateProcess(originalName: "p", name: " ", config: ProcessConfig(command: "a"), for: id) }
        expect(.emptyName, "updateTest") { try store.updateTest(originalName: "t", name: "", config: TestConfig(command: "a"), for: id) }
        expect(.emptyName, "updateCheck") { try store.updateCheck(originalName: "c", name: " ", config: CheckConfig(command: "a"), for: id) }
        #expect(store.projects == before)
        #expect(ConfigFile.rawData(in: folder) == bytes)
    }

    @Test func takenNamesAreRefused() throws {
        let (store, id, folder) = try makeStore()
        try store.addProcess(name: "p", config: ProcessConfig(command: "a"), for: id)
        try store.addProcess(name: "q", config: ProcessConfig(command: "b"), for: id)
        try store.addTest(name: "t", config: TestConfig(command: "a"), for: id)
        try store.addTest(name: "u", config: TestConfig(command: "b"), for: id)
        try store.addCheck(name: "c", config: CheckConfig(command: "a"), for: id)
        try store.addCheck(name: "d", config: CheckConfig(command: "b"), for: id)
        let before = store.projects
        let bytes = ConfigFile.rawData(in: folder)
        expect(.nameTaken, "addProcess") { try store.addProcess(name: "p", config: ProcessConfig(command: "x"), for: id) }
        expect(.nameTaken, "addTest") { try store.addTest(name: "t", config: TestConfig(command: "x"), for: id) }
        expect(.nameTaken, "addCheck") { try store.addCheck(name: "c", config: CheckConfig(command: "x"), for: id) }
        expect(.nameTaken, "updateProcess") { try store.updateProcess(originalName: "q", name: "p", config: ProcessConfig(command: "x"), for: id) }
        expect(.nameTaken, "updateTest") { try store.updateTest(originalName: "u", name: "t", config: TestConfig(command: "x"), for: id) }
        expect(.nameTaken, "updateCheck") { try store.updateCheck(originalName: "d", name: "c", config: CheckConfig(command: "x"), for: id) }
        #expect(store.projects == before)
        #expect(ConfigFile.rawData(in: folder) == bytes)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.processes?["p"]?.command == "a")
        #expect(reread.processes?["q"]?.command == "b")
    }

    @Test func anUpdateOfAnItemThatIsGoneIsItemGone() throws {
        let (store, id, _) = try makeStore()
        // Nothing of any kind is there, and then a neighbour is, but not the one named.
        expect(.itemGone, "updateProcess") { try store.updateProcess(originalName: "p", name: "p", config: ProcessConfig(command: "a"), for: id) }
        try store.addProcess(name: "other", config: ProcessConfig(command: "a"), for: id)
        try store.addTest(name: "other", config: TestConfig(command: "a"), for: id)
        try store.addCheck(name: "other", config: CheckConfig(command: "a"), for: id)
        expect(.itemGone, "updateProcess") { try store.updateProcess(originalName: "p", name: "p", config: ProcessConfig(command: "a"), for: id) }
        expect(.itemGone, "updateTest") { try store.updateTest(originalName: "t", name: "t", config: TestConfig(command: "a"), for: id) }
        expect(.itemGone, "updateCheck") { try store.updateCheck(originalName: "c", name: "c", config: CheckConfig(command: "a"), for: id) }
    }

    @Test func aRemoveOfAnUnknownNameIsUnknownItem() throws {
        let (store, id, _) = try makeStore()
        expect(.unknownItem, "removeProcess, none at all") { try store.removeProcess(name: "p", for: id) }
        try store.addProcess(name: "other", config: ProcessConfig(command: "a"), for: id)
        try store.addTest(name: "other", config: TestConfig(command: "a"), for: id)
        try store.addCheck(name: "other", config: CheckConfig(command: "a"), for: id)
        expect(.unknownItem, "removeProcess") { try store.removeProcess(name: "p", for: id) }
        expect(.unknownItem, "removeTest") { try store.removeTest(name: "t", for: id) }
        expect(.unknownItem, "removeCheck") { try store.removeCheck(name: "c", for: id) }
    }

    @Test func emptyAndTakenSlotsAreRefused() throws {
        let (store, id, folder) = try makeStore()
        expect(.emptySlot, "addTerminalRow") { try store.addTerminalRow(slot: "  ", for: id) }
        expect(.emptySlot, "addAgentRow") { try store.addAgentRow(slot: "", type: "claude", for: id) }
        try store.addTerminalRow(slot: "t", for: id)
        try store.addTerminalRow(slot: "u", for: id)
        try store.addAgentRow(slot: "a", type: "claude", for: id)
        try store.addAgentRow(slot: "b", type: "claude", for: id)
        let before = store.projects
        let bytes = ConfigFile.rawData(in: folder)
        expect(.slotTaken, "addTerminalRow") { try store.addTerminalRow(slot: "t", for: id) }
        expect(.slotTaken, "addAgentRow") { try store.addAgentRow(slot: "a", type: "claude", for: id) }
        expect(.emptySlot, "addTerminalRow") { try store.addTerminalRow(slot: " ", for: id) }
        let u = try #require(store.projects.first?.terminals.first { $0.slot == "u" }).id
        let agentB = try #require(store.projects.first?.terminals.first { $0.slot == "b" }).id
        expect(.emptySlot, "updateConfigRow") {
            try store.updateConfigRow(u, slot: " ", type: "", prefix: "", fixedNaming: false, for: id)
        }
        expect(.slotTaken, "updateConfigRow terminal") {
            try store.updateConfigRow(u, slot: "t", type: "", prefix: "", fixedNaming: false, for: id)
        }
        expect(.slotTaken, "updateConfigRow agent") {
            try store.updateConfigRow(agentB, slot: "a", type: "claude", prefix: "", fixedNaming: false, for: id)
        }
        #expect(store.projects == before)
        #expect(ConfigFile.rawData(in: folder) == bytes)
    }

    /// The slot is unique per kind: an agent and a terminal may share one.
    @Test func anAgentAndATerminalMayShareASlot() throws {
        let (store, id, folder) = try makeStore()
        try store.addAgentRow(slot: "shared", type: "claude", for: id)
        try store.addTerminalRow(slot: "shared", for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.agents.map(\.slot) == ["shared"])
        #expect(reread.terminals == ["shared"])
    }

    @Test func aRowThatIsNotOfTheWorkspaceIsUnknownRow() throws {
        let (store, id, _) = try makeStore()
        // A real row, of another workspace of the same store.
        let otherFolder = makeTempFolder()
        _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: ["theirs"]), in: otherFolder)
        try store.addProject(url: otherFolder)
        try store.approveAllPending()
        let theirs = try #require(store.projects.first { $0.url.standardizedFileURL == otherFolder.standardizedFileURL }?.terminals.first).id
        for row in [UUID(), theirs] {
            expect(.unknownRow, "updateConfigRow") {
                try store.updateConfigRow(row, slot: "s", type: "", prefix: "", fixedNaming: false, for: id)
            }
            expect(.unknownRow, "removeConfigRow") { try store.removeConfigRow(row, for: id) }
            expect(.unknownRow, "moveConfigRow") { try store.moveConfigRow(row, to: 0, for: id) }
        }
        #expect(store.projects.flatMap(\.terminals).contains { $0.id == theirs })
    }

    @Test func aPositionOutsideTheKindIsBadPosition() throws {
        let (store, id, folder) = try makeStore()
        try store.addAgentRow(slot: "a1", type: "claude", for: id)
        try store.addAgentRow(slot: "a2", type: "claude", for: id)
        try store.addAgentRow(slot: "a3", type: "claude", for: id)
        try store.addTerminalRow(slot: "t1", for: id)
        try store.addTerminalRow(slot: "t2", for: id)
        let bytes = ConfigFile.rawData(in: folder)
        let agent = try #require(store.projects.first?.terminals.first { $0.slot == "a1" }).id
        let terminal = try #require(store.projects.first?.terminals.first { $0.slot == "t1" }).id
        expect(.badPosition, "agent to -1") { try store.moveConfigRow(agent, to: -1, for: id) }
        expect(.badPosition, "agent to 3") { try store.moveConfigRow(agent, to: 3, for: id) }
        expect(.badPosition, "terminal to -1") { try store.moveConfigRow(terminal, to: -1, for: id) }
        // Three agents would allow 2, but this is a terminal: only 0 and 1 exist.
        expect(.badPosition, "terminal to 2") { try store.moveConfigRow(terminal, to: 2, for: id) }
        #expect(ConfigFile.rawData(in: folder) == bytes)
    }

    // MARK: shell_init

    @Test func setShellInitWritesLinesAndDropsBlanks() throws {
        let (store, id, folder) = try makeStore()
        try store.setShellInit(["export PATH=$HOME/bin:$PATH", "  ", "source ~/env.sh"], for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.shellInit == ["export PATH=$HOME/bin:$PATH", "source ~/env.sh"])
        #expect(store.pendingConfigApprovals.isEmpty)
    }

    @Test func setShellInitToEmptyRemovesTheKey() throws {
        let (store, id, folder) = try makeStore(
            config: WorkspaceConfig(name: nil, agents: [], terminals: [], shellInit: ["export X=1"])
        )
        try store.setShellInit([], for: id)
        let raw = try #require(ConfigFile.rawData(in: folder))
        #expect(!String(decoding: raw, as: UTF8.self).contains("shell_init"))
    }

    // MARK: processes

    @Test func addProcessWritesDefinitionAndAutoApproves() throws {
        let (store, id, folder) = try makeStore()
        try store.addProcess(
            name: "web", config: ProcessConfig(command: "npm run dev", autoStart: true), for: id
        )
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.processes?["web"]?.command == "npm run dev")
        #expect(reread.processes?["web"]?.autoStart == true)
        // The command is a shell line; typing it on the page is agreeing to it.
        #expect(store.pendingConfigApprovals.isEmpty)
        #expect(store.pendingConfigApprovals[id] == nil)
    }

    @Test func addProcessKeepsTheFirstOfTwoWithOneName() throws {
        let (store, id, _) = try makeStore()
        try store.addProcess(name: "web", config: ProcessConfig(command: "a"), for: id)
        expect(.nameTaken, "addProcess") { try store.addProcess(name: "web", config: ProcessConfig(command: "b"), for: id) }
        #expect(store.projects.first?.configProcesses?["web"]?.command == "a")
    }

    @Test func updateProcessRenamesAndRefusesCollision() throws {
        let (store, id, folder) = try makeStore()
        try store.addProcess(name: "web", config: ProcessConfig(command: "npm run dev"), for: id)
        try store.addProcess(name: "api", config: ProcessConfig(command: "go run ."), for: id)
        // Rename web -> server, editing its command in the same move.
        try store.updateProcess(originalName: "web", name: "server",
                                config: ProcessConfig(command: "npm start"), for: id)
        // Renaming onto an existing name is refused.
        expect(.nameTaken, "updateProcess") {
            try store.updateProcess(originalName: "api", name: "server",
                                    config: ProcessConfig(command: "go run ."), for: id)
        }
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.processes?["web"] == nil)
        #expect(reread.processes?["server"]?.command == "npm start")
        #expect(reread.processes?["api"]?.command == "go run .")
    }

    @Test func removeProcessClearsSectionWhenEmpty() throws {
        let (store, id, folder) = try makeStore()
        try store.addProcess(name: "web", config: ProcessConfig(command: "npm run dev"), for: id)
        try store.removeProcess(name: "web", for: id)
        let raw = try #require(ConfigFile.rawData(in: folder))
        #expect(!String(decoding: raw, as: UTF8.self).contains("processes"))
    }

    /// A hand-written process that sets only `command` must not gain `auto_start`,
    /// `env` and the rest as noise when a different process is edited.
    @Test func editingOneProcessKeepsAnotherMinimal() throws {
        let (store, id, folder) = try makeStore(config: WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["lean": ProcessConfig(command: "make")]
        ))
        try store.addProcess(name: "extra", config: ProcessConfig(command: "make test"), for: id)
        let raw = String(decoding: try #require(ConfigFile.rawData(in: folder)), as: UTF8.self)
        #expect(!raw.contains("auto_start"))
        #expect(!raw.contains("\"env\""))
    }

    // MARK: tests

    @Test func addTestWritesDefinition() throws {
        let (store, id, folder) = try makeStore()
        try store.addTest(name: "phpstan", config: TestConfig(command: "phpstan analyse"), for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.tests?["phpstan"]?.command == "phpstan analyse")
        #expect(store.pendingConfigApprovals.isEmpty)
    }

    @Test func updateAndRemoveTest() throws {
        let (store, id, folder) = try makeStore()
        try store.addTest(name: "unit", config: TestConfig(command: "phpunit"), for: id)
        try store.updateTest(originalName: "unit", name: "phpunit",
                             config: TestConfig(command: "php artisan test"), for: id)
        let renamed = try #require(try ConfigFile.read(in: folder))
        #expect(renamed.tests?["phpunit"]?.command == "php artisan test")
        try store.removeTest(name: "phpunit", for: id)
        let raw = String(decoding: try #require(ConfigFile.rawData(in: folder)), as: UTF8.self)
        #expect(!raw.contains("tests"))
    }

    // MARK: checks

    @Test func addUpdateAndRemoveCheck() throws {
        let (store, id, folder) = try makeStore()
        try store.addCheck(name: "deps", config: CheckConfig(command: "composer validate"), for: id)
        try store.updateCheck(originalName: "deps", name: "lock",
                              config: CheckConfig(command: "composer validate", message: "run install"), for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.checks?["deps"] == nil)
        #expect(reread.checks?["lock"]?.message == "run install")
        try store.removeCheck(name: "lock", for: id)
        let raw = String(decoding: try #require(ConfigFile.rawData(in: folder)), as: UTF8.self)
        #expect(!raw.contains("checks"))
    }

    // MARK: agents and terminals

    @Test func addAgentRowWritesAgentEntry() throws {
        let (store, id, folder) = try makeStore()
        try store.addAgentRow(slot: "Opus", type: "claude --model claude-opus-5",
                              prefix: "[default]", for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        let agent = try #require(reread.agents.first)
        #expect(agent.slot == "Opus")
        #expect(agent.type == "claude --model claude-opus-5")
        #expect(agent.prefix == "[default]")
        #expect(store.pendingConfigApprovals.isEmpty)
    }

    @Test func addTerminalRowWritesLabel() throws {
        let (store, id, folder) = try makeStore()
        try store.addTerminalRow(slot: "server logs", for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.terminals == ["server logs"])
    }

    @Test func updateConfigRowEditsIdleAgentType() throws {
        let (store, id, folder) = try makeStore()
        try store.addAgentRow(slot: "a", type: "claude", for: id)
        let refId = try #require(store.projects.first?.terminals.first).id
        try store.updateConfigRow(refId, slot: "a", type: "codex --model o3",
                                  prefix: "", fixedNaming: true, for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        let agent = try #require(reread.agents.first)
        #expect(agent.type == "codex --model o3")
        #expect(agent.fixedNaming)
    }

    /// A running agent row keeps the line it was started with; only slot and the
    /// display fields change. Matches `ConfigReconcile.apply`'s running-row rule.
    @Test func updateConfigRowLeavesRunningAgentLineAlone() async throws {
        let (store, id, folder) = try makeStore()
        let project = try #require(store.projects.first)
        // A live agent row: opened with the default `claude` line (command nil).
        let ref = try await store.openSessionThrowing(for: project, kind: .claude)
        try store.updateConfigRow(ref.id, slot: "renamed", type: "codex",
                                  prefix: "[x]", fixedNaming: false, for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        let agent = try #require(reread.agents.first)
        #expect(agent.slot == "renamed")
        #expect(agent.prefix == "[x]")
        // The type stayed `claude` (written as the default): the session runs it.
        #expect(agent.type == "claude")
    }

    /// Spec section 12: a rename keeps the row, and so its session.
    @Test func aRenameKeepsTheRowAndItsSessionForATerminal() async throws {
        let (store, id, folder) = try makeStore()
        let project = try #require(store.projects.first)
        let ref = try await store.openSessionThrowing(for: project, kind: .terminal)
        #expect(!ref.sessionId.isEmpty)
        try store.updateConfigRow(ref.id, slot: "logs", type: "", prefix: "", fixedNaming: false, for: id)
        let row = try #require(store.projects.first?.terminals.first)
        #expect(store.projects.first?.terminals.count == 1)
        #expect(row.id == ref.id)
        #expect(row.sessionId == ref.sessionId)
        #expect(row.slot == "logs")
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.terminals == ["logs"])
    }

    @Test func aRenameKeepsTheRowAndItsSessionForAnAgent() async throws {
        let (store, id, folder) = try makeStore()
        let project = try #require(store.projects.first)
        let ref = try await store.openSessionThrowing(for: project, kind: .claude)
        #expect(!ref.sessionId.isEmpty)
        let commandBefore = ref.command
        try store.updateConfigRow(ref.id, slot: "planner", type: "codex", prefix: "", fixedNaming: false, for: id)
        let row = try #require(store.projects.first?.terminals.first)
        #expect(store.projects.first?.terminals.count == 1)
        #expect(row.id == ref.id)
        #expect(row.sessionId == ref.sessionId)
        #expect(row.command == commandBefore)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.agents.map(\.slot) == ["planner"])
    }

    // MARK: moving and removing rows

    @Test func moveConfigRowReordersWithinKind() throws {
        let (store, id, folder) = try makeStore()
        try store.addTerminalRow(slot: "first", for: id)
        try store.addTerminalRow(slot: "second", for: id)
        try store.addTerminalRow(slot: "third", for: id)
        let third = try #require(store.projects.first?.terminals.first { $0.slot == "third" })
        // Move "third" (index 2) to the front.
        try store.moveConfigRow(third.id, to: 0, for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.terminals == ["third", "first", "second"])
    }

    /// Reordering one kind leaves the other kind's rows and order alone.
    @Test func moveConfigRowLeavesTheOtherKindAlone() throws {
        let (store, id, folder) = try makeStore()
        try store.addAgentRow(slot: "agentA", type: "claude", for: id)
        try store.addTerminalRow(slot: "t1", for: id)
        try store.addTerminalRow(slot: "t2", for: id)
        let t2 = try #require(store.projects.first?.terminals.first { $0.slot == "t2" })
        try store.moveConfigRow(t2.id, to: 0, for: id)
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.agents.map(\.slot) == ["agentA"])
        #expect(reread.terminals == ["t2", "t1"])
    }

    @Test func moveConfigRowTakesTheIndexAndKeepsEveryRowsSession() async throws {
        let (store, id, folder) = try makeStore()
        try store.addAgentRow(slot: "agentA", type: "claude", for: id)
        let project = try #require(store.projects.first)
        // The first terminal row is a live one; two declared rows follow it.
        let first = try await store.openSessionThrowing(for: project, kind: .terminal)
        try store.addTerminalRow(slot: "second", for: id)
        try store.addTerminalRow(slot: "third", for: id)
        let before = try #require(store.projects.first?.terminals)
        let agentBefore = try #require(before.first { $0.kind == .claude })
        let second = try #require(before.first { $0.slot == "second" })
        let third = try #require(before.first { $0.slot == "third" })

        try store.moveConfigRow(first.id, to: 2, for: id)

        let after = try #require(store.projects.first?.terminals)
        #expect(after.map(\.id) == [agentBefore.id, second.id, third.id, first.id])
        #expect(after.first { $0.id == first.id }?.sessionId == first.sessionId)
        #expect(after.first { $0.id == second.id }?.sessionId == "")
        let reread = try #require(try ConfigFile.read(in: folder))
        #expect(reread.agents.map(\.slot) == ["agentA"])
        #expect(reread.terminals == ["second", "third", first.slot])
    }

    /// An edit that commits puts the kinds back in file order (agents, then terminals), so one
    /// that changes nothing is seen by the order of a store that was not in that order to begin
    /// with, and by the lines agreed to.
    @Test func movingARowToItsOwnIndexLeavesTheStoreAsItWas() async throws {
        let (store, id, _) = try makeStore()
        let project = try #require(store.projects.first)
        let terminal = try await store.openSessionThrowing(for: project, kind: .terminal)
        try store.addAgentRow(slot: "agentA", type: "claude", for: id)
        let agent = try #require(store.projects.first?.terminals.first { $0.kind == .claude })
        #expect(store.projects.first?.terminals.map(\.id) == [terminal.id, agent.id])

        let approved = store.approvedCommands
        try store.moveConfigRow(terminal.id, to: 0, for: id)

        #expect(store.projects.first?.terminals.map(\.id) == [terminal.id, agent.id])
        #expect(store.approvedCommands == approved)
    }

    @Test func removeConfigRowClosesItsSessionAndDropsItFromTheFile() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = ProjectStore(defaults: makeDefaults(), service: fake)
        let folder = makeTempFolder()
        _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: []), in: folder)
        try store.addProject(url: folder)
        let id = try #require(store.projects.first).id
        let project = try #require(store.projects.first)
        let ref = try await store.openSessionThrowing(for: project, kind: .terminal)
        #expect(ref.sessionId == "sess-A")
        #expect(try #require(try ConfigFile.read(in: folder)).terminals == [ref.slot])

        let closed = await closing(fake) { try store.removeConfigRow(ref.id, for: id) }

        #expect(closed == "sess-A")
        #expect(store.projects.first?.terminals.isEmpty == true)
        #expect(try #require(try ConfigFile.read(in: folder)).terminals.isEmpty)
    }

    /// Runs `body` and waits, with no timer, for the close it makes of a session.
    private func closing(_ fake: FakeTerminalService, _ body: () throws -> Void) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            fake.onClose = { _ in continuation.resume() }
            do { try body() } catch { Issue.record("threw \(error)"); continuation.resume() }
        }
        fake.onClose = nil
        return fake.closeCalls.last
    }

    // MARK: emitConfig

    @Test func aRowOpenedWhileTheFileWaitsLeavesTheFileAlone() async throws {
        let (store, id, folder) = try makePendingStore()
        let bytes = ConfigFile.rawData(in: folder)
        let project = try #require(store.projects.first)
        let ref = try await store.openSessionThrowing(for: project, kind: .terminal)
        #expect(ConfigFile.rawData(in: folder) == bytes)
        #expect(store.projects.first?.terminals.contains { $0.id == ref.id } == true)
        try store.approveConfig(commands: store.pendingConfigApprovals[id] ?? [], for: id)
        #expect(store.projects.first?.terminals.contains { $0.id == ref.id } == true)
        #expect(store.localOnlyTerminals.contains(ref.id))
    }

    @Test func aRowOpenedWhileTheFileCannotBeReadLeavesTheFileAlone() async throws {
        let (store, _, folder) = try makeUnreadableStore()
        let bytes = ConfigFile.rawData(in: folder)
        let project = try #require(store.projects.first)
        _ = try await store.openSessionThrowing(for: project, kind: .terminal)
        #expect(ConfigFile.rawData(in: folder) == bytes)
    }

    // MARK: a write that fails takes effect nowhere

    private struct FailWorld {
        let store: ProjectStore
        let id: UUID
        let folder: URL
        let launcher: FakeProcessLauncher
        let fake: FakeTerminalService
        /// A terminal row with a session, after a declared one called "second".
        let session: TerminalRef
    }

    private func makeFailWorld() async throws -> FailWorld {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let launcher = FakeProcessLauncher()
        let store = ProjectStore(defaults: makeDefaults(), service: fake,
                                 processSupervisor: ProcessSupervisor(launcher: launcher))
        let folder = makeTempFolder()
        _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: ["second"]), in: folder)
        try store.addProject(url: folder)
        try store.approveAllPending()
        let project = try #require(store.projects.first)
        let session = try await store.openSessionThrowing(for: project, kind: .terminal)
        #expect(store.projects.first?.terminals.map(\.slot) == ["second", session.slot])
        return FailWorld(store: store, id: project.id, folder: folder, launcher: launcher, fake: fake, session: session)
    }

    /// Makes the folder unwritable, runs the edit, and says what a failed edit must have left
    /// alone. The edit is run again with the folder writable, which must succeed.
    private func assertFailedWriteChangesNothing(
        _ world: FailWorld, _ name: String, _ edit: (ProjectStore, UUID) throws -> Void
    ) async throws {
        let store = world.store
        let before = store.projects
        let approved = store.approvedCommands
        let bytes = ConfigFile.rawData(in: world.folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: world.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: world.folder.path) }
        do {
            try edit(store, world.id)
            Issue.record("\(name) did not throw")
        } catch {
            guard case ConfigEditError.writeFailed = error else { Issue.record("\(name) threw \(error)"); return }
        }
        #expect(store.projects == before, "\(name): the workspace is as it was")
        #expect(store.approvedCommands == approved, "\(name): nothing was approved")
        #expect(world.launcher.launches.isEmpty, "\(name): nothing was started")
        #expect(ConfigFile.rawData(in: world.folder) == bytes, "\(name): the file is as it was")
        #expect(store.notices.messages.last == nil, "\(name): no alert")
        // The session is not released: give a close every chance to run.
        for _ in 0..<50 { await Task.yield() }
        #expect(world.fake.closeCalls.isEmpty, "\(name): the session is still open")
        #expect(store.projects.first?.terminals.contains { $0.sessionId == "sess-A" } == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: world.folder.path)
        try edit(store, world.id)
    }

    @Test func aFailedWriteOfAnAutoStartProcessChangesNothing() async throws {
        let world = try await makeFailWorld()
        try await assertFailedWriteChangesNothing(world, "addProcess") {
            try $0.addProcess(name: "web", config: ProcessConfig(command: "serve", autoStart: true), for: $1)
        }
        #expect(try #require(try ConfigFile.read(in: world.folder)).processes?["web"]?.command == "serve")
    }

    @Test func aFailedWriteOfARenameChangesNothing() async throws {
        let world = try await makeFailWorld()
        let row = world.session.id
        try await assertFailedWriteChangesNothing(world, "updateConfigRow") {
            try $0.updateConfigRow(row, slot: "logs", type: "", prefix: "", fixedNaming: false, for: $1)
        }
        #expect(try #require(try ConfigFile.read(in: world.folder)).terminals == ["second", "logs"])
        #expect(world.store.projects.first?.terminals.last?.sessionId == "sess-A")
    }

    @Test func aFailedWriteOfARowRemoveChangesNothing() async throws {
        let world = try await makeFailWorld()
        let row = world.session.id
        let (closes, signal) = AsyncStream<String>.makeStream()
        world.fake.onClose = { signal.yield($0) }
        try await assertFailedWriteChangesNothing(world, "removeConfigRow") {
            try $0.removeConfigRow(row, for: $1)
        }
        // The retry released the session, once the file had been written.
        var closed: String?
        for await session in closes { closed = session; break }
        #expect(closed == "sess-A")
        #expect(try #require(try ConfigFile.read(in: world.folder)).terminals == ["second"])
    }

    @Test func aFailedWriteOfAMoveChangesNothing() async throws {
        let world = try await makeFailWorld()
        let row = world.session.id
        try await assertFailedWriteChangesNothing(world, "moveConfigRow") {
            try $0.moveConfigRow(row, to: 0, for: $1)
        }
        #expect(try #require(try ConfigFile.read(in: world.folder)).terminals == [world.session.slot, "second"])
    }

    // MARK: a write that fails

    /// A rewrite for a caller with nobody to tell (`emitConfig`, here after a rename)
    /// that fails raises one notice, with the sentence the alert has always shown for it.
    @Test func aFailedRewriteForNobodyRaisesOneNotice() throws {
        let (store, _, folder) = try makeStore(config: WorkspaceConfig(name: nil, agents: [], terminals: ["one"]))
        let project = try #require(store.projects.first)
        let row = try #require(project.terminals.first)
        #expect(store.notices.notices.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        var expected: String?
        do {
            _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: ["x"]), in: folder)
        } catch {
            expected = error.localizedDescription
        }
        let words = try #require(expected)

        store.rename(row, in: project, to: "two")
        #expect(store.notices.messages == [words])
    }

    @Test func aFileThatCannotBeWrittenThrowsWriteFailedAndNoAlert() throws {
        let (store, id, folder) = try makeStore()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        do {
            try store.addProcess(name: "web", config: ProcessConfig(command: "a"), for: id)
            Issue.record("addProcess did not throw")
        } catch {
            guard case .writeFailed(let words) = error else {
                Issue.record("threw \(error)")
                return
            }
            #expect(!words.isEmpty)
        }
        #expect(store.notices.messages.last == nil)
    }

    @Test func aFileThatIsGoneWhenTheEditIsWrittenIsNotAGoodWrite() throws {
        let (store, id, folder) = try makeStore()
        let before = store.projects
        let approved = store.approvedCommands
        try FileManager.default.removeItem(at: ConfigFile.url(in: folder))
        #expect(store.configSyncEnabled.contains(id))
        do {
            try store.addProcess(name: "web", config: ProcessConfig(command: "serve"), for: id)
            Issue.record("addProcess did not throw")
        } catch {
            #expect(error == .syncOff)
        }
        #expect(store.projects == before)
        #expect(store.approvedCommands == approved)
        #expect(!store.configSyncEnabled.contains(id))
        #expect(!FileManager.default.fileExists(atPath: ConfigFile.url(in: folder).path))
    }
}
