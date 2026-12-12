import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The ten `config.*` methods, and `needs_approval` of `workspace.create`, through `handle`.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ControlDispatcherConfigTests {
    private struct World {
        let dispatcher: ControlDispatcher
        let store: ProjectStore
        let id: UUID
        let folder: URL
    }

    private func makeFolder(named name: String = "proj") -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore() -> ProjectStore {
        ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                     service: FakeTerminalService(), gitProvider: FakeGitInfoProvider(),
                     processSupervisor: ProcessSupervisor(launcher: FakeProcessLauncher()))
    }

    /// One workspace whose file is `config`, read and approved: edits are allowed.
    private func make(_ config: WorkspaceConfig = WorkspaceConfig(name: nil, agents: [], terminals: [])) throws -> World {
        let store = makeStore()
        let folder = makeFolder()
        _ = try ConfigFile.write(config, in: folder)
        try store.addProject(url: folder)
        try store.approveAllPending()
        let id = try #require(store.projects.first).id
        store.reconcileWithFile(id)
        return World(dispatcher: ControlDispatcher(store: store), store: store, id: id, folder: folder)
    }

    /// One workspace whose file holds a process line nobody approved.
    private func makePending() throws -> World {
        let store = makeStore()
        let folder = makeFolder()
        _ = try ConfigFile.write(WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["web": ProcessConfig(command: "echo waiting"), "db": ProcessConfig(command: "echo db")]),
            in: folder)
        try store.addProject(url: folder)
        let id = try #require(store.projects.first).id
        try #require(store.pendingConfigApprovals[id] != nil)
        return World(dispatcher: ControlDispatcher(store: store), store: store, id: id, folder: folder)
    }

    private func makeUnreadable() throws -> World {
        let store = makeStore()
        let folder = makeFolder()
        try Data("{ this is not json".utf8).write(to: ConfigFile.url(in: folder))
        try store.addProject(url: folder)
        let id = try #require(store.projects.first).id
        try #require(store.configReadErrors[id] != nil)
        return World(dispatcher: ControlDispatcher(store: store), store: store, id: id, folder: folder)
    }

    private func makeSyncOff() throws -> World {
        let store = makeStore()
        let folder = makeFolder()
        try store.addProject(url: folder)
        let id = try #require(store.projects.first).id
        try #require(!store.configSyncEnabled.contains(id))
        return World(dispatcher: ControlDispatcher(store: store), store: store, id: id, folder: folder)
    }

    private func call<T: Encodable>(_ w: World, _ method: String, _ params: T) async throws -> Result<Data, ControlError> {
        await w.dispatcher.handle(method: method, params: try ControlJSON.encode(params))
    }

    private func ok<T: Encodable>(_ w: World, _ method: String, _ params: T,
                                  sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let result = try await call(w, method, params)
        switch result {
        case let .success(data): #expect(data == ControlJSON.emptyObject, sourceLocation: sourceLocation)
        case let .failure(error):
            Issue.record("\(method) answered \(error.code): \(error.message)", sourceLocation: sourceLocation)
        }
    }

    private func refused<T: Encodable>(_ w: World, _ method: String, _ params: T, _ code: String, _ message: String,
                                       sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let result = try await call(w, method, params)
        guard case let .failure(error) = result else {
            Issue.record("\(method) answered a result where an error was expected", sourceLocation: sourceLocation)
            return
        }
        #expect(error.code == code, "\(error.code): \(error.message)", sourceLocation: sourceLocation)
        #expect(error.message == message, sourceLocation: sourceLocation)
    }

    private func file(_ w: World) throws -> WorkspaceConfig {
        try #require(try ConfigFile.read(in: w.folder))
    }

    private func entry(_ w: World) throws -> WorkspaceConfigState {
        try #require(ControlStateEncoder.config(from: w.store).first { $0.workspace == w.id })
    }

    private let invalid = ControlErrorCode.invalid
    private let notFound = ControlErrorCode.notFound
    private let malformed = "The parameters are missing or malformed."

    // MARK: approve, enable sync, apply

    @Test func approveWithTheExactListApprovesAndAnswersEmpty() async throws {
        let w = try makePending()
        let lines = try #require(w.store.pendingConfigApprovals[w.id])
        try await ok(w, ControlMethod.configApprove, ConfigApproveParams(workspace: w.id, commands: lines))
        #expect(w.store.pendingConfigApprovals[w.id] == nil)
        #expect(try entry(w).pending.isEmpty)
        #expect(try entry(w).processes.map(\.name) == ["db", "web"])
    }

    @Test func approveWithAStaleListApprovesOnlyWhatIsPending() async throws {
        let w = try makePending()
        let lines = try #require(w.store.pendingConfigApprovals[w.id])
        let one = try #require(lines.first)
        try await ok(w, ControlMethod.configApprove, ConfigApproveParams(workspace: w.id, commands: [one, "echo not there"]))
        let rest = try #require(w.store.pendingConfigApprovals[w.id])
        #expect(!rest.contains(one))
        #expect(rest.count == lines.count - 1)
        // Only a pending line is ever approved, so a line no file has brought yet is not.
        #expect(w.store.approvedCommands[w.id] == [one])
        // Approve the rest, then a later file brings the line the client named early.
        try await ok(w, ControlMethod.configApprove, ConfigApproveParams(workspace: w.id, commands: rest))
        _ = try ConfigFile.write(WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["web": ProcessConfig(command: "echo waiting"), "db": ProcessConfig(command: "echo db"),
                        "late": ProcessConfig(command: "echo not there")]), in: w.folder)
        try await ok(w, ControlMethod.configApply, WorkspaceParams(workspace: w.id))
        #expect(w.store.pendingConfigApprovals[w.id] == ["echo not there"])
    }

    @Test func approveWithNothingPendingChangesNothing() async throws {
        let w = try make()
        let approved = w.store.approvedCommands
        try await ok(w, ControlMethod.configApprove, ConfigApproveParams(workspace: w.id, commands: ["echo x"]))
        #expect(w.store.approvedCommands == approved)
        #expect(w.store.pendingConfigApprovals[w.id] == nil)
    }

    @Test func enableSyncWritesTheFileAndTurnsSyncOn() async throws {
        let w = try makeSyncOff()
        try await ok(w, ControlMethod.configEnableSync, WorkspaceParams(workspace: w.id))
        #expect(ConfigFile.exists(in: w.folder))
        #expect(try entry(w).sync)
        #expect(w.store.notices.messages.last == nil)
    }

    @Test func enableSyncAdoptsAFileFoundOnDiskAndAnswersSuccess() async throws {
        let w = try makeSyncOff()
        let written = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: [],
                                                           processes: ["web": ProcessConfig(command: "echo hi")]),
                                           in: w.folder)
        try await ok(w, ControlMethod.configEnableSync, WorkspaceParams(workspace: w.id))
        #expect(try entry(w).sync)
        #expect(try entry(w).pending == ["echo hi"])
        #expect(ConfigFile.rawData(in: w.folder) == written)
        #expect(w.store.notices.messages.last == nil)
    }

    @Test func applyReadsTheFileAgain() async throws {
        let w = try make()
        _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: ["extra"]), in: w.folder)
        #expect(try entry(w).terminals.isEmpty)
        try await ok(w, ControlMethod.configApply, WorkspaceParams(workspace: w.id))
        #expect(try entry(w).terminals.map(\.slot) == ["extra"])
    }

    // MARK: items

    @Test func setAddsAndReplacesAProcess() async throws {
        let w = try make()
        let value = ProcessValue(command: "npm start", kind: "daemon", autoStart: true, env: ["A": "1"])
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "web", value: .process(value)))
        let added = try #require(try file(w).processes?["web"])
        #expect(added == ProcessConfig(command: "npm start", kind: .daemon, autoStart: true, env: ["A": "1"]))
        #expect(try entry(w).processes == [ProcessDefinition(name: "web", value: value)])

        let changed = ProcessValue(command: "npm run dev")
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "site", originalName: "web", value: .process(changed)))
        #expect(try file(w).processes == ["site": ProcessConfig(command: "npm run dev")])
        #expect(try entry(w).processes.map(\.name) == ["site"])
    }

    @Test func setAddsAndReplacesATest() async throws {
        let w = try make()
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "unit", value: .test(TestValue(command: "swift test"))))
        #expect(try file(w).tests == ["unit": TestConfig(command: "swift test")])
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "all", originalName: "unit",
                                         value: .test(TestValue(command: "make test", env: ["X": "y"]))))
        #expect(try file(w).tests == ["all": TestConfig(command: "make test", env: ["X": "y"])])
        #expect(try entry(w).tests.map(\.name) == ["all"])
    }

    @Test func setAddsAndReplacesACheck() async throws {
        let w = try make()
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "lint", value: .check(CheckValue(command: "swiftlint"))))
        #expect(try file(w).checks == ["lint": CheckConfig(command: "swiftlint")])
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "style", originalName: "lint",
                                         value: .check(CheckValue(command: "fmt", message: "m", watch: "Sources"))))
        #expect(try file(w).checks == ["style": CheckConfig(command: "fmt", message: "m", watch: "Sources")])
        #expect(try entry(w).checks.map(\.name) == ["style"])
    }

    @Test func removeRemovesEachKind() async throws {
        let w = try make(WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["p": ProcessConfig(command: "a")], tests: ["t": TestConfig(command: "b")],
            checks: ["c": CheckConfig(command: "c")]))
        for kind in [JobKind.process, .test, .check] {
            let name = ["process": "p", "test": "t", "check": "c"][kind.rawValue]!
            try await ok(w, ControlMethod.configItemRemove, JobRef(workspace: w.id, kind: kind, name: name))
        }
        let after = try file(w)
        #expect(after.processes?.isEmpty ?? true)
        #expect(after.tests?.isEmpty ?? true)
        #expect(after.checks?.isEmpty ?? true)
    }

    @Test func everyFieldOfAValueSurvivesTheConfigPartAndBack() async throws {
        let w = try make()
        let process = ProcessValue(command: "run", kind: "short_running", stop: "kill it", status: "echo s",
                                   autoStart: true, autoRestart: true, restartWhenChanged: ["a", "b"],
                                   env: ["K": "v"], allowEmptyVars: true, shellInit: ["x", "y"])
        let test = TestValue(command: "t", env: ["T": "1"], allowEmptyVars: true, shellInit: ["s"])
        let check = CheckValue(command: "c", message: "m", watch: "Sources")
        try await ok(w, ControlMethod.configItemSet, ConfigItemSetParams(workspace: w.id, name: "p", value: .process(process)))
        try await ok(w, ControlMethod.configItemSet, ConfigItemSetParams(workspace: w.id, name: "t", value: .test(test)))
        try await ok(w, ControlMethod.configItemSet, ConfigItemSetParams(workspace: w.id, name: "c", value: .check(check)))
        let first = try entry(w)
        #expect(first.processes == [ProcessDefinition(name: "p", value: process)])
        #expect(first.tests == [TestDefinition(name: "t", value: test)])
        #expect(first.checks == [CheckDefinition(name: "c", value: check)])
        // The part's definitions, decoded as the package's values and sent back, change nothing.
        let part = try ControlJSON.decode(WorkspaceConfigState.self, from: try ControlJSON.encode(first))
        let before = try file(w)
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "p2", originalName: "p", value: .process(part.processes[0].value)))
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "t2", originalName: "t", value: .test(part.tests[0].value)))
        try await ok(w, ControlMethod.configItemSet,
                     ConfigItemSetParams(workspace: w.id, name: "c2", originalName: "c", value: .check(part.checks[0].value)))
        let after = try entry(w)
        #expect(after.processes.map(\.value) == [process])
        #expect(after.tests.map(\.value) == [test])
        #expect(after.checks.map(\.value) == [check])
        #expect(try file(w).processes?["p2"] == before.processes?["p"])
        #expect(try file(w).tests?["t2"] == before.tests?["t"])
        #expect(try file(w).checks?["c2"] == before.checks?["c"])
    }

    // MARK: rows and shell init

    @Test func rowAddAddsAnAgentWithItsDefaultsAndATerminal() async throws {
        let w = try make()
        try await ok(w, ControlMethod.configRowAdd, ConfigRowAddParams(workspace: w.id, kind: .agent, slot: "main"))
        try await ok(w, ControlMethod.configRowAdd,
                     ConfigRowAddParams(workspace: w.id, kind: .agent, slot: "other", type: "codex",
                                        prefix: "x", fixedNaming: true))
        try await ok(w, ControlMethod.configRowAdd,
                     ConfigRowAddParams(workspace: w.id, kind: .terminal, slot: "shell", type: "codex",
                                        prefix: "ignored", fixedNaming: true))
        let saved = try file(w)
        #expect(saved.agents == [
            WorkspaceConfig.Agent(slot: "main", type: "claude"),
            WorkspaceConfig.Agent(slot: "other", type: "codex", fixedNaming: true, prefix: "x"),
        ])
        #expect(saved.terminals == ["shell"])
        let state = try entry(w)
        #expect(state.agents.map(\.slot) == ["main", "other"])
        #expect(state.terminals.map(\.slot) == ["shell"])
    }

    /// A workspace of the declared terminal rows `slots`, the first of which is running.
    private func makeSessionWorld(_ slots: [String]) async throws
        -> (world: World, fake: FakeTerminalService, row: UUID, session: String) {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!, service: fake,
                                 processSupervisor: ProcessSupervisor(launcher: FakeProcessLauncher()))
        let folder = makeFolder()
        _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: slots), in: folder)
        try store.addProject(url: folder)
        try store.approveAllPending()
        let project = try #require(store.projects.first)
        let row = try #require(project.terminals.first { $0.slot == slots[0] })
        try await store.activateThrowing(row, in: project, show: false)
        let world = World(dispatcher: ControlDispatcher(store: store), store: store, id: project.id, folder: folder)
        let session = try #require(sessionOf(row.id, world))
        return (world, fake, row.id, session)
    }

    /// The row's session in the `workspaces` part, nil for a row that is not there or has none.
    private func sessionOf(_ row: UUID, _ w: World) -> String? {
        let session = ControlStateEncoder.workspaces(from: w.store).first?.terminals.first { $0.id == row }?.session
        return session?.isEmpty == false ? session : nil
    }

    @Test func rowUpdateKeepsTheRowAndItsSession() async throws {
        let (w, _, row, session) = try await makeSessionWorld(["shell", "other"])
        try await ok(w, ControlMethod.configRowUpdate, ConfigRowUpdateParams(workspace: w.id, row: row, slot: "renamed"))
        #expect(try file(w).terminals.contains("renamed"))
        #expect(sessionOf(row, w) == session)
        #expect(try entry(w).terminals.contains { $0.row == row && $0.slot == "renamed" })
    }

    @Test func rowMoveKeepsTheRowAndItsSession() async throws {
        let (w, _, row, session) = try await makeSessionWorld(["shell", "other"])
        try await ok(w, ControlMethod.configRowMove, ConfigRowMoveParams(workspace: w.id, row: row, to: 1))
        #expect(try file(w).terminals == ["other", "shell"])
        #expect(sessionOf(row, w) == session)
        #expect(try entry(w).terminals.map(\.row).last == row)
    }

    @Test func rowRemoveReleasesTheSessionOnlyAfterAGoodWrite() async throws {
        let (w, fake, row, session) = try await makeSessionWorld(["shell", "other"])
        // A folder that cannot be written: the row and its session stay, nothing is closed.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: w.folder.path)
        let refusedResult = try await call(w, ControlMethod.configRowRemove, ConfigRowParams(workspace: w.id, row: row))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: w.folder.path)
        guard case let .failure(error) = refusedResult else { Issue.record("expected a failure"); return }
        #expect(error.code == ControlErrorCode.failed)
        #expect(fake.closeCalls.isEmpty)
        #expect(sessionOf(row, w) == session)
        // A good write releases it.
        try await ok(w, ControlMethod.configRowRemove, ConfigRowParams(workspace: w.id, row: row))
        await controlUntil("the session being closed") { fake.closeCalls == [session] }
        #expect(fake.closeCalls == [session])
        #expect(try file(w).terminals == ["other"])
        #expect(sessionOf(row, w) == nil)
    }

    @Test func rowUpdateKeepsWhatItIsNotSent() async throws {
        let w = try make(WorkspaceConfig(name: nil, agents: [
            WorkspaceConfig.Agent(slot: "a", type: "codex", fixedNaming: true, prefix: "p")], terminals: []))
        let row = try #require(try entry(w).agents.first).row
        try await ok(w, ControlMethod.configRowUpdate, ConfigRowUpdateParams(workspace: w.id, row: row, slot: "b"))
        #expect(try file(w).agents == [WorkspaceConfig.Agent(slot: "b", type: "codex", fixedNaming: true, prefix: "p")])
        try await ok(w, ControlMethod.configRowUpdate,
                     ConfigRowUpdateParams(workspace: w.id, row: row, slot: "b", type: "claude", prefix: "", fixedNaming: false))
        #expect(try file(w).agents == [WorkspaceConfig.Agent(slot: "b", type: "claude")])
    }

    @Test func rowRemoveRemovesTheRowFromFileAndState() async throws {
        let w = try make(WorkspaceConfig(name: nil, agents: [], terminals: ["a", "b"]))
        let row = try #require(try entry(w).terminals.first).row
        try await ok(w, ControlMethod.configRowRemove, ConfigRowParams(workspace: w.id, row: row))
        #expect(try file(w).terminals == ["b"])
        #expect(try entry(w).terminals.map(\.slot) == ["b"])
    }

    @Test func rowMoveGivesTheRowItsIndexAmongItsKind() async throws {
        let w = try make(WorkspaceConfig(name: nil, agents: [], terminals: ["a", "b", "c"]))
        let row = try #require(try entry(w).terminals.first).row
        try await ok(w, ControlMethod.configRowMove, ConfigRowMoveParams(workspace: w.id, row: row, to: 2))
        #expect(try file(w).terminals == ["b", "c", "a"])
        #expect(try entry(w).terminals.map(\.slot) == ["b", "c", "a"])
    }

    @Test func setShellInitWritesTheLines() async throws {
        let w = try make()
        try await ok(w, ControlMethod.configSetShellInit, ConfigShellInitParams(workspace: w.id, lines: ["a", "b"]))
        #expect(try file(w).shellInit == ["a", "b"])
        #expect(try entry(w).shellInit == ["a", "b"])
    }

    // MARK: the mapping table

    @Test func anUnknownWorkspaceIsNotFoundOnEveryMethod() async throws {
        let w = try make()
        let none = UUID()
        let message = "No such workspace."
        try await refused(w, ControlMethod.configApprove, ConfigApproveParams(workspace: none, commands: []), notFound, message)
        try await refused(w, ControlMethod.configEnableSync, WorkspaceParams(workspace: none), notFound, message)
        try await refused(w, ControlMethod.configApply, WorkspaceParams(workspace: none), notFound, message)
        try await refused(w, ControlMethod.configItemSet,
                          ConfigItemSetParams(workspace: none, name: "a", value: .test(TestValue(command: "x"))),
                          notFound, message)
        try await refused(w, ControlMethod.configItemRemove, JobRef(workspace: none, kind: .test, name: "a"), notFound, message)
        try await refused(w, ControlMethod.configRowAdd, ConfigRowAddParams(workspace: none, kind: .terminal, slot: "a"),
                          notFound, message)
        try await refused(w, ControlMethod.configRowUpdate, ConfigRowUpdateParams(workspace: none, row: UUID(), slot: "a"),
                          notFound, message)
        try await refused(w, ControlMethod.configRowRemove, ConfigRowParams(workspace: none, row: UUID()), notFound, message)
        try await refused(w, ControlMethod.configRowMove, ConfigRowMoveParams(workspace: none, row: UUID(), to: 0),
                          notFound, message)
        try await refused(w, ControlMethod.configSetShellInit, ConfigShellInitParams(workspace: none, lines: []),
                          notFound, message)
    }

    @Test func syncOffApprovalPendingAndUnreadableRefuseAnEdit() async throws {
        let off = try makeSyncOff()
        try await refused(off, ControlMethod.configSetShellInit, ConfigShellInitParams(workspace: off.id, lines: ["a"]),
                          invalid, "Config sync is off for this workspace.")
        let pending = try makePending()
        let bytes = ConfigFile.rawData(in: pending.folder)
        try await refused(pending, ControlMethod.configSetShellInit,
                          ConfigShellInitParams(workspace: pending.id, lines: ["a"]),
                          invalid, "The workspace's wietty.json waits for approval.")
        #expect(ConfigFile.rawData(in: pending.folder) == bytes)
        let unreadable = try makeUnreadable()
        try await refused(unreadable, ControlMethod.configSetShellInit,
                          ConfigShellInitParams(workspace: unreadable.id, lines: ["a"]),
                          invalid, "The workspace's wietty.json cannot be read.")
    }

    @Test func enableSyncWhenSyncIsOnIsRefused() async throws {
        let w = try make()
        try await refused(w, ControlMethod.configEnableSync, WorkspaceParams(workspace: w.id),
                          invalid, "Config sync is already on.")
        #expect(w.store.notices.messages.last == nil)
    }

    @Test func aTakenAndAnEmptyNameAreRefused() async throws {
        let w = try make(WorkspaceConfig(name: nil, agents: [], terminals: [],
                                         processes: ["web": ProcessConfig(command: "a")]))
        try await refused(w, ControlMethod.configItemSet,
                          ConfigItemSetParams(workspace: w.id, name: "web", value: .process(ProcessValue(command: "b"))),
                          invalid, "That name is already in use.")
        try await refused(w, ControlMethod.configItemSet,
                          ConfigItemSetParams(workspace: w.id, name: "  ", value: .process(ProcessValue(command: "b"))),
                          invalid, "A name cannot be empty.")
    }

    @Test func aReplacementOfWhatWasRenamedMeanwhileIsGone() async throws {
        let w = try make()
        try await refused(w, ControlMethod.configItemSet,
                          ConfigItemSetParams(workspace: w.id, name: "b", originalName: "a",
                                              value: .check(CheckValue(command: "x"))),
                          invalid, "It was renamed or removed meanwhile.")
    }

    @Test func removingWhatIsNotThereIsNotFoundPerKind() async throws {
        let w = try make()
        try await refused(w, ControlMethod.configItemRemove, JobRef(workspace: w.id, kind: .process, name: "a"),
                          notFound, "No such process.")
        try await refused(w, ControlMethod.configItemRemove, JobRef(workspace: w.id, kind: .test, name: "a"),
                          notFound, "No such test.")
        try await refused(w, ControlMethod.configItemRemove, JobRef(workspace: w.id, kind: .check, name: "a"),
                          notFound, "No such check.")
    }

    @Test func slotsRowsAndPositionsAreRefused() async throws {
        let w = try make(WorkspaceConfig(name: nil, agents: [], terminals: ["a", "b"]))
        try await refused(w, ControlMethod.configRowAdd, ConfigRowAddParams(workspace: w.id, kind: .terminal, slot: "a"),
                          invalid, "That slot is already in use.")
        try await refused(w, ControlMethod.configRowAdd, ConfigRowAddParams(workspace: w.id, kind: .terminal, slot: " "),
                          invalid, "A slot cannot be empty.")
        let row = try #require(try entry(w).terminals.first).row
        try await refused(w, ControlMethod.configRowMove, ConfigRowMoveParams(workspace: w.id, row: row, to: 2),
                          invalid, "That position does not exist.")
        try await refused(w, ControlMethod.configRowMove, ConfigRowMoveParams(workspace: w.id, row: UUID(), to: 0),
                          notFound, "No such row.")
        try await refused(w, ControlMethod.configRowRemove, ConfigRowParams(workspace: w.id, row: UUID()),
                          notFound, "No such row.")
        try await refused(w, ControlMethod.configRowUpdate, ConfigRowUpdateParams(workspace: w.id, row: UUID(), slot: "z"),
                          notFound, "No such row.")
    }

    @Test func aFileThatCannotBeWrittenIsFailedWithTheSystemsWords() async throws {
        let w = try make()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: w.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: w.folder.path) }
        let result = try await call(w, ControlMethod.configSetShellInit, ConfigShellInitParams(workspace: w.id, lines: ["a"]))
        guard case let .failure(error) = result else { Issue.record("expected a failure"); return }
        #expect(error.code == ControlErrorCode.failed)
        // The system's own words for the same write.
        let words: String? = {
            do { _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: []), in: w.folder); return nil }
            catch { return error.localizedDescription }
        }()
        #expect(words != nil)
        #expect(error.message == words)
        #expect(w.store.notices.messages.last == nil)
    }

    // MARK: malformed params

    @Test func malformedParamsAreInvalid() async throws {
        let w = try make()
        let item = #"{"workspace":"\#(w.id.uuidString)","kind":"mystery","name":"a","value":{"command":"x"}}"#
        let result = await w.dispatcher.handle(method: ControlMethod.configItemSet, params: Data(item.utf8))
        guard case let .failure(error) = result else { Issue.record("expected a failure"); return }
        #expect(error.code == invalid)
        #expect(error.message == malformed)
        let move = #"{"workspace":"\#(w.id.uuidString)","row":"\#(UUID().uuidString)"}"#
        let moved = await w.dispatcher.handle(method: ControlMethod.configRowMove, params: Data(move.utf8))
        guard case let .failure(error2) = moved else { Issue.record("expected a failure"); return }
        #expect(error2.code == invalid)
        #expect(error2.message == malformed)
    }

    @Test func aProcessKindThatIsNoKindIsInvalid() async throws {
        let w = try make()
        let value = ProcessValue(command: "x", kind: "sometimes")
        try await refused(w, ControlMethod.configItemSet,
                          ConfigItemSetParams(workspace: w.id, name: "a", value: .process(value)),
                          invalid, "kind must be 'long_running', 'daemon' or 'short_running'.")
        #expect(try file(w).processes?["a"] == nil)
    }

    // MARK: workspace.create and what is not repeated

    @Test func createOnAFolderThatNeedsApprovalSaysSoAndLeavesNoAlert() async throws {
        let store = makeStore()
        let dispatcher = ControlDispatcher(store: store)
        let w = World(dispatcher: dispatcher, store: store, id: UUID(), folder: makeFolder())
        _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: [],
                                                 processes: ["web": ProcessConfig(command: "echo waiting")]), in: w.folder)
        let result = try await call(w, ControlMethod.workspaceCreate, WorkspaceCreateParams(path: w.folder.path))
        guard case let .success(data) = result else { Issue.record("failed"); return }
        let created = try ControlJSON.decode(WorkspaceCreateResult.self, from: data)
        #expect(created.needsApproval)
        #expect(store.pendingConfigApprovals[created.workspace] != nil)
        #expect(store.notices.messages.last == nil)
    }

    @Test func createOnAPlainFolderDoesNotNeedApproval() async throws {
        let store = makeStore()
        let w = World(dispatcher: ControlDispatcher(store: store), store: store, id: UUID(), folder: makeFolder())
        let result = try await call(w, ControlMethod.workspaceCreate, WorkspaceCreateParams(path: w.folder.path))
        guard case let .success(data) = result else { Issue.record("failed"); return }
        #expect(try ControlJSON.decode(WorkspaceCreateResult.self, from: data).needsApproval == false)
    }

    @Test func aRefusalNeverRepeatsTheNameItWasSent() async throws {
        let w = try make(WorkspaceConfig(name: nil, agents: [], terminals: [],
                                         processes: ["zzz-unique-name": ProcessConfig(command: "a")]))
        let result = try await call(w, ControlMethod.configItemSet,
                                    ConfigItemSetParams(workspace: w.id, name: "zzz-unique-name",
                                                        value: .process(ProcessValue(command: "b"))))
        guard case let .failure(error) = result else { Issue.record("expected a failure"); return }
        #expect(!error.message.contains("zzz-unique-name"))
    }
}
