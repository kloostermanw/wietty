import Foundation
import Observation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What the local card gets through `LocalWorkspaceExtras`, compared with the
/// store's own values: before the card drew from the models, `ContentView` read
/// each of these from the store and handed it to the card.
@MainActor
@Suite struct LocalWorkspaceExtrasTests {
    private final class Flag: @unchecked Sendable { var fired = false }

    private func makeFolder() -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(service: FakeTerminalService = FakeTerminalService(),
                           git: FakeGitInfoProvider = FakeGitInfoProvider(),
                           fresh: FakeFreshnessProvider = FakeFreshnessProvider()) -> ProjectStore {
        ProjectStore(defaults: UserDefaults(suiteName: "test.extras.\(UUID().uuidString)")!,
                     service: service, gitProvider: git, freshProvider: fresh,
                     processSupervisor: ProcessSupervisor(launcher: FakeProcessLauncher()),
                     testSupervisor: TestSupervisor(launcher: FakeProcessLauncher()),
                     checkSupervisor: CheckSupervisor(launcher: FakeProcessLauncher()))
    }

    /// A store with two workspaces. The first has an agent row with a live title, a
    /// job and a bell, and a terminal row. The second has none.
    private func makeBusyStore() async throws -> ProjectStore {
        let service = FakeTerminalService()
        service.handles = [TerminalHandle(sessionId: "sess-A", windowId: "w1"),
                           TerminalHandle(sessionId: "sess-T", windowId: "w1")]
        let store = makeStore(service: service)
        store.addProject(url: makeFolder())
        store.addProject(url: makeFolder())
        await store.openClaude(for: store.projects[0])
        await store.openTerminal(for: store.projects[0])
        try #require(store.projects[0].terminals.map(\.sessionId) == ["sess-A", "sess-T"])
        store.handle(.job(sessionId: "sess-A", jobName: "2.1.203"))
        store.handle(.title(sessionId: "sess-A", name: "running tests"))
        store.handle(.bell(sessionId: "sess-A"))
        return store
    }

    // MARK: Processes, tests and checks

    @Test func processesTestsAndChecksAreTheStoresOwn() throws {
        let store = makeStore()
        let folder = makeFolder()
        store.addProject(url: folder)
        store.addProject(url: makeFolder())
        let id = store.projects[0].id
        let config = WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["queue": ProcessConfig(command: "queue"), "npm": ProcessConfig(command: "npm")],
            tests: ["phpunit": TestConfig(command: "phpunit")],
            checks: ["lint": CheckConfig(command: "lint"), "deps": CheckConfig(command: "deps")])
        store.processes.apply(config, projectId: id, directory: folder)
        store.testSupervisor.apply(config, projectId: id, directory: folder)
        store.checkSupervisor.apply(config, projectId: id, directory: folder)

        let extras = LocalWorkspaceExtras(store: store)

        // The same live objects, in the same order, as the card was handed before.
        let processes = extras.processes(for: id)
        #expect(processes.map(\.name) == ["npm", "queue"])
        #expect(processes.map(ObjectIdentifier.init)
            == store.processes.processes(for: id).map(ObjectIdentifier.init))
        let tests = extras.tests(for: id)
        #expect(tests.map(\.name) == ["phpunit"])
        #expect(tests.map(ObjectIdentifier.init)
            == store.testSupervisor.tests(for: id).map(ObjectIdentifier.init))
        let checks = extras.checks(for: id)
        #expect(checks.map(\.name).sorted() == ["deps", "lint"])
        #expect(checks.map(ObjectIdentifier.init)
            == store.checkSupervisor.checks(for: id).map(ObjectIdentifier.init))

        // By workspace: the other one has none of them.
        let other = store.projects[1].id
        #expect(extras.processes(for: other).isEmpty)
        #expect(extras.tests(for: other).isEmpty)
        #expect(extras.checks(for: other).isEmpty)
    }

    // MARK: Freshness, the config flags, collapse, agents

    @Test func freshnessIsTheStoresOwnAndEmptyWithoutResults() async throws {
        let fresh = FakeFreshnessProvider()
        fresh.results = [FreshnessResult(name: "composer", actionNeeded: true,
                                         message: "run composer install")]
        let store = makeStore(fresh: fresh)
        store.addProject(url: makeFolder())
        let id = store.projects[0].id
        store.addCheck(name: "composer", config: CheckConfig(command: "check"), for: id)
        await store.refreshAllGitInfo()
        let stored = try #require(store.freshness[id])
        try #require(stored.needsAttention)

        let extras = LocalWorkspaceExtras(store: store)
        #expect(extras.freshness(for: id) == stored)
        #expect(extras.freshness(for: UUID()).isEmpty)
    }

    @Test func theConfigFlagsAreTheStoresOwn() throws {
        let store = makeStore()
        let folder = makeFolder()
        store.addProject(url: folder)
        store.addProject(url: makeFolder())
        let id = store.projects[0].id
        let other = store.projects[1].id
        let extras = LocalWorkspaceExtras(store: store)

        #expect(extras.isSyncEnabled(id) == false)
        #expect(extras.configChanged(id) == false)

        store.enableConfigSync(for: store.projects[0])
        #expect(extras.isSyncEnabled(id) == store.isSyncEnabled(store.projects[0]))
        #expect(extras.isSyncEnabled(id))
        #expect(extras.isSyncEnabled(other) == false)

        try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: ["Terminal 1"]),
                             in: folder)
        store.configFileDidChange(id)
        try #require(store.configChangedOnDisk.contains(id))
        #expect(extras.configChanged(id))
        #expect(extras.configChanged(other) == false)
    }

    /// A workspace that left the store has no sync to turn on, so nothing offers to.
    @Test func aWorkspaceThatIsGoneReadsAsSynced() {
        let extras = LocalWorkspaceExtras(store: makeStore())
        #expect(extras.isSyncEnabled(UUID()))
        #expect(extras.isCollapsed(UUID()) == false)
    }

    @Test func collapseIsTheWorkspacesOwn() {
        let store = makeStore()
        store.addProject(url: makeFolder())
        store.addProject(url: makeFolder())
        let extras = LocalWorkspaceExtras(store: store)
        #expect(extras.isCollapsed(store.projects[0].id) == store.projects[0].collapsed)

        store.toggleCollapsed(store.projects[0])
        #expect(extras.isCollapsed(store.projects[0].id) == store.projects[0].collapsed)
        #expect(extras.isCollapsed(store.projects[0].id) != extras.isCollapsed(store.projects[1].id))
    }

    @Test func theAgentsAreTheStoresList() {
        let store = makeStore()
        let extras = LocalWorkspaceExtras(store: store)
        #expect(extras.agents == store.agents)
        store.agents = []
        #expect(extras.agents.isEmpty)
    }

    // MARK: By row

    @Test func programStatusIsTheRowsOwn() async throws {
        let store = try await makeBusyStore()
        let agent = store.projects[0].terminals[0]
        let terminal = store.projects[0].terminals[1]
        store.handle(.programStatus(sessionId: "sess-A",
                                    .report(.set(id: nil, ProgramStatusRecord(state: .working)))))
        let record = try #require(store.programStatusSummary(for: agent))

        let extras = LocalWorkspaceExtras(store: store)
        #expect(extras.programStatus(row: agent.id) == ProgramStatusIndicator(record))
        #expect(extras.programStatus(row: agent.id) != nil)
        #expect(extras.programStatus(row: terminal.id) == nil)
        #expect(extras.programStatus(row: UUID()) == nil)
    }

    @Test func theLocalOnlyMarkerIsTheStoresOwn() async throws {
        let service = FakeTerminalService()
        service.handles = [TerminalHandle(sessionId: "s1", windowId: "w1"),
                           TerminalHandle(sessionId: "s2", windowId: "w1")]
        let store = makeStore(service: service)
        let folder = makeFolder()
        store.addProject(url: folder)
        store.enableConfigSync(for: store.projects[0])
        await store.openClaude(for: store.projects[0])
        await store.openClaude(for: store.projects[0])
        // An edit from outside that drops the second row, which the store keeps as a
        // row of its own.
        try ConfigFile.write(
            WorkspaceConfig(name: nil, agents: [.init(slot: "Claude 1", type: "claude")], terminals: []),
            in: folder)
        store.reconcileWithFile(store.projects[0].id)
        let kept = store.projects[0].terminals[0].id
        let dropped = store.projects[0].terminals[1].id
        try #require(store.localOnlyTerminals == [dropped])

        let extras = LocalWorkspaceExtras(store: store)
        #expect(extras.isLocalOnly(row: dropped))
        #expect(extras.isLocalOnly(row: kept) == false)
    }

    // MARK: The models, mapped in process

    /// The two halves together are what the control channel serves: the workspace
    /// the section hands the card, with each row replaced by what the leaf asks for,
    /// is the encoder's own value for the store.
    @Test func theWorkspaceWithItsCurrentRowsIsWhatTheChannelServes() async throws {
        let git = FakeGitInfoProvider()
        let service = FakeTerminalService()
        service.handles = [TerminalHandle(sessionId: "sess-A", windowId: "w1"),
                           TerminalHandle(sessionId: "sess-T", windowId: "w1")]
        let store = makeStore(service: service, git: git)
        let folder = makeFolder()
        store.addProject(url: folder)
        store.addProject(url: makeFolder())
        git.results[folder.standardizedFileURL.path] = GitInfo(
            branch: "feature/x", behind: 2, ahead: 5, hasUpstream: true,
            upstreamRef: "origin/feature/x", baseAhead: 1, baseBehind: 3, hasBase: true,
            baseRef: "origin/develop", issueNumber: 29, prNumber: 42,
            checks: ChecksSummary(passing: 3, failing: 1, cancelled: 0, skipped: 2, pending: 1))
        await store.refreshAllGitInfo()
        await store.openClaude(for: store.projects[0])
        await store.openTerminal(for: store.projects[0])
        store.handle(.job(sessionId: "sess-A", jobName: "2.1.203"))
        store.handle(.title(sessionId: "sess-A", name: "running tests"))
        store.handle(.bell(sessionId: "sess-A"))
        try #require(store.gitInfo[store.projects[0].id] != nil)

        let extras = LocalWorkspaceExtras(store: store)
        let drawn = store.projects.map { project -> Workspace in
            var workspace = extras.workspace(for: project)
            workspace.terminals = workspace.terminals.map(extras.currentRow)
            return workspace
        }

        let served = ControlStateEncoder.workspaces(from: store)
        #expect(drawn == served)
        // And the store really is in a state where the two halves differ.
        let agent = try #require(served.first?.terminals.first)
        #expect(agent.label == "running tests")
        #expect(agent.running)
        #expect(agent.needsAttention)
        #expect(served.first?.git?.baseRef == "origin/develop")
    }

    /// What the section's half carries for a row: its identity and its stored name,
    /// which is what the card needs to place the row, select it and copy its id.
    @Test func theSectionsHalfCarriesTheRowsIdentity() async throws {
        let store = try await makeBusyStore()
        let project = store.projects[0]
        let workspace = LocalWorkspaceExtras(store: store).workspace(for: project)

        #expect(workspace.id == project.id)
        #expect(workspace.name == project.name)
        #expect(workspace.terminals.map(\.id) == project.terminals.map(\.id))
        #expect(workspace.terminals.map(\.session) == ["sess-A", "sess-T"])
        #expect(workspace.terminals.map(\.kind) == [RowKind.claude, RowKind.terminal])
        #expect(workspace.terminals.map(\.label) == project.terminals.map(\.displayName))
    }

    /// Issue #60: a title, a job or a bell must not redraw the section, or an open
    /// context menu closes under the pointer. So building the section's half reads
    /// none of the three, and the leaf's half reads them.
    @Test func buildingTheSectionsHalfDoesNotWatchWhatTicks() async throws {
        let store = try await makeBusyStore()
        let extras = LocalWorkspaceExtras(store: store)

        let section = Flag()
        withObservationTracking {
            for project in store.projects { _ = extras.workspace(for: project) }
        } onChange: { section.fired = true }

        store.handle(.title(sessionId: "sess-A", name: "another title"))
        store.handle(.job(sessionId: "sess-A", jobName: "zsh"))
        store.handle(.bell(sessionId: "sess-T"))
        #expect(section.fired == false)

        let row = try #require(extras.workspace(for: store.projects[0]).terminals.first)
        let leaf = Flag()
        withObservationTracking { _ = extras.currentRow(row) } onChange: { leaf.fired = true }
        store.handle(.title(sessionId: "sess-A", name: "a third title"))
        #expect(leaf.fired)
    }

    /// A change the section does draw is still watched there.
    @Test func buildingTheSectionsHalfWatchesTheRowsThemselves() async throws {
        let store = try await makeBusyStore()
        let extras = LocalWorkspaceExtras(store: store)
        let section = Flag()
        withObservationTracking {
            for project in store.projects { _ = extras.workspace(for: project) }
        } onChange: { section.fired = true }

        store.removeTerminal(store.projects[0].terminals[1], in: store.projects[0])
        #expect(section.fired)
    }

    /// A row that left the store between a draw and its leaf is answered as given.
    @Test func aRowThatIsGoneIsAnsweredAsItWasGiven() {
        let extras = LocalWorkspaceExtras(store: makeStore())
        let row = TerminalRow(id: UUID(), session: "s", label: "gone", kind: RowKind.terminal,
                              running: false, exited: false, needsAttention: false)
        #expect(extras.currentRow(row) == row)
    }
}

/// The colour of the checks line, which the card used to take from the core's
/// `ChecksSummary.status` and now works out from the model's counts.
@MainActor
@Suite struct ChecksLineStatusTests {
    @Test(arguments: [
        [0, 0, 0, 0, 0], [3, 0, 0, 0, 0], [3, 0, 0, 2, 0], [3, 0, 0, 0, 1],
        [3, 1, 0, 0, 0], [3, 0, 1, 0, 0], [3, 1, 0, 0, 4], [0, 0, 1, 0, 4], [0, 0, 0, 5, 0],
    ])
    func theStatusIsTheCoresForTheSameCounts(_ counts: [Int]) {
        let core = ChecksSummary(passing: counts[0], failing: counts[1], cancelled: counts[2],
                                 skipped: counts[3], pending: counts[4])
        let model = ControlStateEncoder.git(GitInfo(branch: "b", behind: 0, ahead: 0,
                                                    hasUpstream: false, checks: core)).checks
        let status = model.map(ChecksLineView.status(of:))
        switch core.status {
        case .failed: #expect(status == .failed)
        case .running: #expect(status == .running)
        case .passed: #expect(status == .passed)
        }
        // The line's text is the serving side's wording, carried in the model.
        #expect(model?.summary == core.summaryText)
    }
}
