import Foundation
import Testing
import WiettyCore
@testable import Wietty

@Suite @MainActor struct MCPToolRouterTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test.\(UUID().uuidString)")!
    }

    private func makeTempFolder(named name: String) -> URL {
        let base = TestScratch.root.appendingPathComponent(UUID().uuidString)
        let url = base.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Builds a store + router with `count` empty workspaces, returning both
    /// plus the fake service so tests can assert on forwarded calls.
    private func makeRouter(
        projectNames: [String] = []
    ) throws -> (router: MCPToolRouter, store: ProjectStore, fake: FakeTerminalService) {
        let fake = FakeTerminalService()
        let store = ProjectStore(defaults: makeDefaults(), service: fake)
        for name in projectNames { try store.addProject(url: makeTempFolder(named: name)) }
        return (MCPToolRouter(store: store), store, fake)
    }

    // MARK: - Projects

    @Test func listProjectsReturnsAllWorkspaces() async throws {
        let (router, _, _) = try makeRouter(projectNames: ["alpha", "beta"])
        let result = try await router.call("list_projects", arguments: [:])
        let names = result["projects"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        #expect(names == ["alpha", "beta"])
    }

    @Test func getProjectByIdReturnsDetailWithTerminals() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let result = try await router.call("get_project", arguments: ["project_id": .string(id.uuidString)])
        #expect(result["name"]?.stringValue == "alpha")
        #expect(result["terminals"]?.arrayValue?.count == 1)
    }

    /// The whole of what `get_project` says about a workspace from a live store that
    /// carries git state, a running agent row, a bell and a job name together: every
    /// member of `git` and of the row, as MCP serves them.
    @Test func getProjectCarriesGitAndTheRowOfALiveStore() async throws {
        let checks = ChecksSummary(passing: 3, failing: 1, cancelled: 0, skipped: 2, pending: 1)
        let provider = DetailGitInfoProvider(
            sync: GitSync(branch: "feature/detail", behind: 2, ahead: 5, hasUpstream: true,
                          upstreamRef: "origin/feature/detail", baseAhead: 1, baseBehind: 3,
                          hasBase: true, baseRef: "main", owner: "acme", repo: "widgets",
                          issueNumber: 29),
            prNumber: 42, checks: checks)
        let store = ProjectStore(defaults: makeDefaults(), service: FakeTerminalService(), gitProvider: provider)
        try store.addProject(url: makeTempFolder(named: "alpha"))
        let project = store.projects[0]
        await store.refreshAllGitInfo()
        let ref = try await store.openSessionThrowing(for: project, kind: .claude)
        store.handle(.job(sessionId: ref.sessionId, jobName: "2.1.203"))
        store.handle(.bell(sessionId: ref.sessionId))

        let result = try await MCPToolRouter(store: store)
            .call("get_project", arguments: ["project_id": .string(project.id.uuidString)])

        #expect(result["id"] == .string(project.id.uuidString))
        #expect(result["name"] == .string("alpha"))
        #expect(result["terminals"] == .array([.object([
            "id": .string(ref.id.uuidString),
            "session_id": .string(ref.sessionId),
            "label": .string("Claude 1"),
            "kind": .string("claude"),
            "run_state": .string("running"),
            "needs_attention": .bool(true),
            "job_name": .string("2.1.203"),
            "project_id": .string(project.id.uuidString),
            "project_name": .string("alpha"),
        ])]))
        #expect(result["git"] == .object([
            "branch": .string("feature/detail"),
            "ahead": .int(5),
            "behind": .int(2),
            "has_upstream": .bool(true),
            "base_ahead": .int(1),
            "base_behind": .int(3),
            "issue_number": .int(29),
            "pr_number": .int(42),
            "issue_url": .string("https://github.com/acme/widgets/issues/29"),
            "pr_url": .string("https://github.com/acme/widgets/pull/42"),
            "checks": .object([
                "passing": .int(3), "failing": .int(1), "cancelled": .int(0),
                "skipped": .int(2), "pending": .int(1), "summary": .string(checks.summaryText),
            ]),
        ]))
    }

    @Test func getProjectUnknownIdThrows() async throws {
        let (router, _, _) = try makeRouter(projectNames: ["alpha"])
        await #expect(throws: MCPToolError.self) {
            _ = try await router.call("get_project", arguments: ["project_id": .string(UUID().uuidString)])
        }
    }

    @Test func getProjectWithoutIdUsesSelectedWorkspace() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha", "beta"])
        let betaId = store.projects[1].id
        _ = try await router.call("select_project", arguments: ["project_id": .string(betaId.uuidString)])
        let result = try await router.call("get_project", arguments: [:])
        #expect(result["name"]?.stringValue == "beta")
    }

    @Test func getProjectWithoutIdOrSelectionThrowsMissingArgument() async throws {
        let (router, _, _) = try makeRouter(projectNames: ["alpha"])
        await #expect(throws: MCPToolError.missingArgument("project_id")) {
            _ = try await router.call("get_project", arguments: [:])
        }
    }

    @Test func createProjectAddsExistingFolder() async throws {
        let (router, store, _) = try makeRouter()
        let folder = makeTempFolder(named: "gamma")
        let result = try await router.call("create_project", arguments: ["path": .string(folder.path)])
        #expect(result["name"]?.stringValue == "gamma")
        #expect(store.projects.map(\.name) == ["gamma"])
    }

    @Test func createProjectWithMissingFolderThrows() async throws {
        let (router, _, _) = try makeRouter()
        await #expect(throws: MCPToolError.failed("The folder does not exist.")) {
            _ = try await router.call("create_project", arguments: ["path": .string("/no/such/folder/wietty-xyz")])
        }
    }

    @Test func createProjectWithAFileThrowsNotAFolder() async throws {
        let (router, store, _) = try makeRouter()
        let file = makeTempFolder(named: "base").appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        await #expect(throws: MCPToolError.failed("The path is not a folder.")) {
            _ = try await router.call("create_project", arguments: ["path": .string(file.path)])
        }
        #expect(store.projects.isEmpty)
    }

    /// Unlike the control channel, MCP answers a folder that already is a workspace
    /// with that workspace, as it did before the store said why it refused.
    @Test func createProjectWithAWorkspaceFolderReturnsThatWorkspace() async throws {
        let (router, store, _) = try makeRouter()
        let folder = makeTempFolder(named: "gamma")
        let link = folder.deletingLastPathComponent().appendingPathComponent("gamma-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let first = try await router.call("create_project", arguments: ["path": .string(folder.path)])
        let again = try await router.call("create_project", arguments: ["path": .string(folder.path)])
        let viaLink = try await router.call("create_project", arguments: ["path": .string(link.path)])
        let id = try #require(first["id"]?.stringValue)
        #expect(again["id"]?.stringValue == id)
        #expect(viaLink["id"]?.stringValue == id)
        #expect(store.projects.count == 1)
    }

    @Test func deleteProjectRemovesWorkspace() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha", "beta"])
        let id = store.projects[0].id
        let result = try await router.call("delete_project", arguments: ["project_id": .string(id.uuidString)])
        #expect(result["deleted"]?.boolValue == true)
        #expect(store.projects.map(\.name) == ["beta"])
    }

    @Test func selectProjectSetsDefaultForLaterCalls() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("select_project", arguments: ["project_id": .string(id.uuidString)])
        #expect(router.selectedProjectId == id)
    }

    // MARK: - Sessions

    @Test func spawnProcessAppendsTerminalSession() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        let result = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        #expect(result["kind"]?.stringValue == "terminal")
        #expect(result["label"]?.stringValue == "Terminal 1")
        #expect(store.projects[0].terminals.count == 1)
        #expect(store.projects[0].terminals[0].kind == .terminal)
    }

    @Test func spawnProcessWithClaudeKindRunsClaude() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        let result = try await router.call(
            "spawn_process", arguments: ["project_id": .string(id.uuidString), "kind": .string("claude")]
        )
        #expect(result["kind"]?.stringValue == "claude")
        #expect(result["label"]?.stringValue == "Claude 1")
        // A shell with `claude` typed into it, the same as a row opened by hand.
        #expect(fake.openCalls.last?.command == nil)
        #expect(fake.sendCalls.last?.text == "claude\n")
    }

    @Test func spawnAgentIsClaudeShorthand() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        let result = try await router.call("spawn_agent", arguments: ["project_id": .string(id.uuidString)])
        #expect(result["kind"]?.stringValue == "claude")
        #expect(fake.openCalls.last?.command == nil)
        #expect(fake.sendCalls.last?.text == "claude\n")
    }

    @Test func spawnProcessRejectsInvalidKind() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        await #expect(throws: MCPToolError.self) {
            _ = try await router.call(
                "spawn_process", arguments: ["project_id": .string(id.uuidString), "kind": .string("banana")]
            )
        }
    }

    @Test func sendInputForwardsTextToService() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        let result = try await router.call(
            "send_input", arguments: ["session_id": .string(sid), "text": .string("ls\n")]
        )
        #expect(result["sent"]?.boolValue == true)
        #expect(fake.sendCalls.last?.sessionId == sid)
        // The trailing newline is rewritten to a carriage return, which is what the
        // Return key sends and what a raw mode reader (Claude Code) treats as submit.
        #expect(fake.sendCalls.last?.text == "ls\r")
    }

    @Test func sendInputRewritesNewlinesToCarriageReturns() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        // Bare LF, CRLF, and an embedded newline all become a single CR each, so
        // every line is submitted the way a keyboard would submit it.
        _ = try await router.call(
            "send_input", arguments: ["session_id": .string(sid), "text": .string("a\nb\r\nc\n")]
        )
        #expect(fake.sendCalls.last?.text == "a\rb\rc\r")
    }

    @Test func sendInputLeavesTextWithoutNewlinesUnchanged() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        // Text meant to land in the input box without submitting stays verbatim.
        _ = try await router.call(
            "send_input", arguments: ["session_id": .string(sid), "text": .string("partial")]
        )
        #expect(fake.sendCalls.last?.text == "partial")
    }

    @Test func sendInputUnknownSessionThrows() async throws {
        let (router, _, _) = try makeRouter(projectNames: ["alpha"])
        await #expect(throws: MCPToolError.unknownSession("nope")) {
            _ = try await router.call("send_input", arguments: ["session_id": .string("nope"), "text": .string("x")])
        }
    }

    @Test func sendInputMissingTextThrows() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        await #expect(throws: MCPToolError.missingArgument("text")) {
            _ = try await router.call("send_input", arguments: ["session_id": .string(sid)])
        }
    }

    @Test func closeProcessClosesAndDropsSession() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        let result = try await router.call("close_process", arguments: ["session_id": .string(sid)])
        #expect(result["closed"]?.boolValue == true)
        #expect(fake.closeCalls.contains(sid))
        #expect(store.projects[0].terminals.isEmpty)
    }

    @Test func selectProcessReturnsFocusResult() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        fake.focusResult = FocusResult(found: true, jobName: "claude")
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        let result = try await router.call("select_process", arguments: ["session_id": .string(sid)])
        #expect(result["found"]?.boolValue == true)
        #expect(result["job_name"]?.stringValue == "claude")
    }

    @Test func renameProcessUpdatesLabel() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        let result = try await router.call(
            "rename_process", arguments: ["session_id": .string(sid), "name": .string("build")]
        )
        #expect(result["label"]?.stringValue == "build")
        #expect(store.projects[0].terminals[0].label == "build")
    }

    @Test func getProcessOutputReturnsContentsAndClampsLines() async throws {
        let (router, store, fake) = try makeRouter(projectNames: ["alpha"])
        fake.readOutputResult = "line one\nline two"
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        let result = try await router.call(
            "get_process_output", arguments: ["session_id": .string(sid), "lines": .int(9999)]
        )
        #expect(result["output"]?.stringValue == "line one\nline two")
        #expect(fake.readOutputCalls.last?.maxLines == 200)
    }

    @Test func restartProcessReopensSessionKeepingRefIdentity() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let originalRefId = store.projects[0].terminals[0].id
        let originalSession = store.projects[0].terminals[0].sessionId
        let result = try await router.call("restart_process", arguments: ["session_id": .string(originalSession)])
        #expect(result["id"]?.stringValue == originalRefId.uuidString)
        #expect(result["session_id"]?.stringValue != originalSession)
        #expect(store.projects[0].terminals.count == 1)
    }

    // MARK: - Listing / status

    @Test func listProcessesSpansAllWorkspaces() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha", "beta"])
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(store.projects[0].id.uuidString)])
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(store.projects[1].id.uuidString)])
        let result = try await router.call("list_processes", arguments: [:])
        #expect(result["processes"]?.arrayValue?.count == 2)
    }

    @Test func listProcessesScopedToWorkspace() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha", "beta"])
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(store.projects[0].id.uuidString)])
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(store.projects[1].id.uuidString)])
        let result = try await router.call(
            "list_processes", arguments: ["project_id": .string(store.projects[0].id.uuidString)]
        )
        #expect(result["processes"]?.arrayValue?.count == 1)
    }

    @Test func getProcessStatusReportsRunState() async throws {
        let (router, store, _) = try makeRouter(projectNames: ["alpha"])
        let id = store.projects[0].id
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(id.uuidString)])
        let sid = store.projects[0].terminals[0].sessionId
        let result = try await router.call("get_process_status", arguments: ["session_id": .string(sid)])
        #expect(result["run_state"]?.stringValue == "running")
        #expect(result["needs_attention"]?.boolValue == false)
    }

    @Test func unknownToolThrows() async throws {
        let (router, _, _) = try makeRouter()
        await #expect(throws: MCPToolError.unknownTool("frobnicate")) {
            _ = try await router.call("frobnicate", arguments: [:])
        }
    }

    // MARK: - Managed processes and tests

    /// Builds a store whose supervisors use fake launchers (so nothing is spawned),
    /// with one workspace carrying the given process and test definitions already
    /// applied. Returns the router, the workspace, and the two fake launchers so a
    /// test can drive output into a running process.
    private func makeManagedRouter(
        processes: [String: ProcessConfig] = [:],
        tests: [String: TestConfig] = [:]
    ) throws -> (router: MCPToolRouter, store: ProjectStore, project: Project, procLauncher: FakeProcessLauncher, testLauncher: FakeProcessLauncher) {
        let procLauncher = FakeProcessLauncher()
        let testLauncher = FakeProcessLauncher()
        let store = ProjectStore(
            defaults: makeDefaults(), service: FakeTerminalService(),
            processSupervisor: ProcessSupervisor(launcher: procLauncher),
            testSupervisor: TestSupervisor(launcher: testLauncher)
        )
        try store.addProject(url: makeTempFolder(named: "alpha"))
        let project = store.projects[0]
        let config = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                     processes: processes, tests: tests)
        store.processes.apply(config, projectId: project.id, directory: project.url)
        store.testSupervisor.apply(config, projectId: project.id, directory: project.url)
        return (MCPToolRouter(store: store), store, project, procLauncher, testLauncher)
    }

    @Test func listManagedProcessesReturnsBothProcessesAndTests() async throws {
        let (router, _, _, _, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")],
            tests: ["phpunit": TestConfig(command: "phpunit")]
        )
        let result = try await router.call("list_managed_processes", arguments: [:])
        let items = result["managed_processes"]?.arrayValue ?? []
        #expect(items.count == 2)
        let byType = Dictionary(grouping: items) { $0["type"]?.stringValue ?? "" }
        #expect(byType["process"]?.first?["name"]?.stringValue == "queue")
        #expect(byType["test"]?.first?["name"]?.stringValue == "phpunit")
    }

    /// The listed id round-trips through `ManagedProcessID`, so what an agent copies
    /// out of the list is the same handle the read tools resolve.
    @Test func listManagedProcessesEmitsResolvableIds() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")]
        )
        let result = try await router.call("list_managed_processes", arguments: [:])
        let id = result["managed_processes"]?.arrayValue?.first?["id"]?.stringValue
        #expect(ManagedProcessID.parse(id ?? "")
            == ManagedProcessID.Parsed(projectId: project.id, name: "queue", isTest: false))
    }

    @Test func listManagedProcessesScopesToOneWorkspace() async throws {
        // A second workspace with its own process must not show up when scoped.
        let procLauncher = FakeProcessLauncher()
        let store = ProjectStore(
            defaults: makeDefaults(), service: FakeTerminalService(),
            processSupervisor: ProcessSupervisor(launcher: procLauncher),
            testSupervisor: TestSupervisor(launcher: FakeProcessLauncher())
        )
        try store.addProject(url: makeTempFolder(named: "alpha"))
        try store.addProject(url: makeTempFolder(named: "beta"))
        for project in store.projects {
            let config = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                         processes: ["queue": ProcessConfig(command: "run-queue")])
            store.processes.apply(config, projectId: project.id, directory: project.url)
        }
        let router = MCPToolRouter(store: store)
        let scoped = try await router.call(
            "list_managed_processes", arguments: ["project_id": .string(store.projects[0].id.uuidString)]
        )
        #expect(scoped["managed_processes"]?.arrayValue?.count == 1)
        let all = try await router.call("list_managed_processes", arguments: [:])
        #expect(all["managed_processes"]?.arrayValue?.count == 2)
    }

    @Test func getManagedProcessOutputReturnsRecentLines() async throws {
        let (router, store, project, procLauncher, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")]
        )
        let process = try #require(store.processes.process(projectId: project.id, name: "queue"))
        process.start()
        procLauncher.last.onOutput("line 1\nline 2\n")
        let id = ManagedProcessID.string(projectId: project.id, name: "queue", isTest: false)
        let result = try await router.call("get_managed_process_output", arguments: ["id": .string(id)])
        #expect(result["id"]?.stringValue == id)
        #expect(result["output"]?.stringValue == "line 1\nline 2")
    }

    @Test func getManagedProcessOutputHonorsLineCount() async throws {
        let (router, store, project, procLauncher, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")]
        )
        let process = try #require(store.processes.process(projectId: project.id, name: "queue"))
        process.start()
        procLauncher.last.onOutput("a\nb\nc\n")
        let id = ManagedProcessID.string(projectId: project.id, name: "queue", isTest: false)
        let result = try await router.call(
            "get_managed_process_output", arguments: ["id": .string(id), "lines": .int(2)]
        )
        #expect(result["output"]?.stringValue == "b\nc")
    }

    /// A process and a test may share a name; the handle's kind keeps their output
    /// separate rather than resolving to whichever the supervisor found first.
    @Test func getManagedProcessOutputSeparatesProcessFromTestOfTheSameName() async throws {
        let (router, store, project, procLauncher, testLauncher) = try makeManagedRouter(
            processes: ["build": ProcessConfig(command: "build-proc")],
            tests: ["build": TestConfig(command: "build-test")]
        )
        let process = try #require(store.processes.process(projectId: project.id, name: "build"))
        process.start()
        procLauncher.last.onOutput("from process\n")
        store.testSupervisor.run(projectId: project.id, name: "build")
        testLauncher.last.onOutput("from test\n")

        let processId = ManagedProcessID.string(projectId: project.id, name: "build", isTest: false)
        let testId = ManagedProcessID.string(projectId: project.id, name: "build", isTest: true)
        let processOut = try await router.call("get_managed_process_output", arguments: ["id": .string(processId)])
        let testOut = try await router.call("get_managed_process_output", arguments: ["id": .string(testId)])
        #expect(processOut["output"]?.stringValue == "from process")
        #expect(testOut["output"]?.stringValue == "from test")
    }

    @Test func getManagedProcessStatusReportsAnIdleProcess() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")]
        )
        let id = ManagedProcessID.string(projectId: project.id, name: "queue", isTest: false)
        let result = try await router.call("get_managed_process_status", arguments: ["id": .string(id)])
        #expect(result["status"]?.stringValue == "idle")
        #expect(result["running"]?.boolValue == false)
        #expect(result["type"]?.stringValue == "process")
    }

    /// A failed process reports "failed" and carries the exit code, which is the field
    /// an agent reaches for when a run went wrong. The `exit_code` member is emitted
    /// only in the `.failed` branch, so it needs a failed process to exercise it.
    @Test func getManagedProcessStatusReportsAFailedProcessWithItsExitCode() async throws {
        let (router, store, project, procLauncher, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")]
        )
        let process = try #require(store.processes.process(projectId: project.id, name: "queue"))
        process.start()
        procLauncher.last.onExit(3)
        let id = ManagedProcessID.string(projectId: project.id, name: "queue", isTest: false)
        let result = try await router.call("get_managed_process_status", arguments: ["id": .string(id)])
        #expect(result["status"]?.stringValue == "failed")
        #expect(result["running"]?.boolValue == false)
        #expect(result["exit_code"]?.intValue == 3)
    }

    @Test func getManagedProcessOutputForUnknownProcessThrows() async throws {
        let (router, _, project, _, _) = try makeManagedRouter()
        let id = ManagedProcessID.string(projectId: project.id, name: "ghost", isTest: false)
        await #expect(throws: MCPToolError.unknownManagedProcess(id)) {
            _ = try await router.call("get_managed_process_output", arguments: ["id": .string(id)])
        }
    }

    @Test func getManagedProcessOutputForMalformedIdThrows() async throws {
        let (router, _, _, _, _) = try makeManagedRouter()
        await #expect {
            _ = try await router.call("get_managed_process_output", arguments: ["id": .string("garbage")])
        } throws: { error in
            guard case MCPToolError.invalidArgument = error else { return false }
            return true
        }
    }

    // MARK: - Running tests

    /// `list_tests` is a tests-only view: a workspace's processes must not leak into
    /// it the way they share `list_managed_processes`.
    @Test func listTestsReturnsOnlyTests() async throws {
        let (router, _, _, _, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")],
            tests: ["phpunit": TestConfig(command: "phpunit")]
        )
        let result = try await router.call("list_tests", arguments: [:])
        let items = result["tests"]?.arrayValue ?? []
        #expect(items.count == 1)
        #expect(items.first?["name"]?.stringValue == "phpunit")
        #expect(items.first?["type"]?.stringValue == "test")
    }

    /// The listed id round-trips as a test handle, so `run_test` resolves exactly what
    /// `list_tests` hands back.
    @Test func listTestsEmitsResolvableTestIds() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let result = try await router.call("list_tests", arguments: [:])
        let id = result["tests"]?.arrayValue?.first?["id"]?.stringValue
        #expect(ManagedProcessID.parse(id ?? "")
            == ManagedProcessID.Parsed(projectId: project.id, name: "phpunit", isTest: true))
    }

    @Test func listTestsScopesToOneWorkspace() async throws {
        let store = ProjectStore(
            defaults: makeDefaults(), service: FakeTerminalService(),
            processSupervisor: ProcessSupervisor(launcher: FakeProcessLauncher()),
            testSupervisor: TestSupervisor(launcher: FakeProcessLauncher())
        )
        try store.addProject(url: makeTempFolder(named: "alpha"))
        try store.addProject(url: makeTempFolder(named: "beta"))
        for project in store.projects {
            let config = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                         tests: ["phpunit": TestConfig(command: "phpunit")])
            store.testSupervisor.apply(config, projectId: project.id, directory: project.url)
        }
        let router = MCPToolRouter(store: store)
        let scoped = try await router.call(
            "list_tests", arguments: ["project_id": .string(store.projects[0].id.uuidString)]
        )
        #expect(scoped["tests"]?.arrayValue?.count == 1)
        let all = try await router.call("list_tests", arguments: [:])
        #expect(all["tests"]?.arrayValue?.count == 2)
    }

    @Test func runTestStartsTheTestAndReportsRunning() async throws {
        let (router, _, project, _, testLauncher) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let id = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        let result = try await router.call("run_test", arguments: ["id": .string(id)])
        // The supervisor forwarded the run to the launcher, and the tool reports the
        // now-running test rather than its pre-run idle state.
        #expect(testLauncher.launches.count == 1)
        #expect(testLauncher.last.command == "phpunit")
        #expect(result["id"]?.stringValue == id)
        #expect(result["status"]?.stringValue == "running")
        #expect(result["running"]?.boolValue == true)
        #expect(result["started"]?.boolValue == true)
    }

    /// A second `run_test` while the first is still in flight starts nothing
    /// (`ManagedProcess.start()` refuses it). Answering `running` regardless would be
    /// byte-identical to a fresh launch, and an agent polling afterwards would read
    /// the in-flight run's verdict as the verdict on its own change.
    @Test func runTestOnAnAlreadyRunningTestFailsLoudly() async throws {
        let (router, _, project, _, testLauncher) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let id = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        _ = try await router.call("run_test", arguments: ["id": .string(id)])
        await #expect {
            _ = try await router.call("run_test", arguments: ["id": .string(id)])
        } throws: { error in
            guard case let MCPToolError.failed(message) = error else { return false }
            return message.contains("already running")
        }
        #expect(testLauncher.launches.count == 1)
    }

    /// `run_all_tests` tolerates an overlapping run rather than throwing (a partial
    /// overlap is normal when tests fan out), so it has to say per row which ones it
    /// actually started.
    @Test func runAllTestsMarksTheTestsItCouldNotStart() async throws {
        let (router, _, project, _, testLauncher) = try makeManagedRouter(
            tests: ["phpunit": TestConfig(command: "phpunit"), "phpstan": TestConfig(command: "phpstan")]
        )
        let id = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        _ = try await router.call("run_test", arguments: ["id": .string(id)])
        let result = try await router.call(
            "run_all_tests", arguments: ["project_id": .string(project.id.uuidString)]
        )
        #expect(testLauncher.launches.map(\.command).sorted() == ["phpstan", "phpunit"])
        let started = (result["tests"]?.arrayValue ?? []).reduce(into: [String: Bool]()) {
            $0[$1["name"]?.stringValue ?? ""] = $1["started"]?.boolValue
        }
        #expect(started == ["phpunit": false, "phpstan": true])
    }

    /// A process id is a valid handle but not a test, so `run_test` must refuse it
    /// rather than silently do nothing (the supervisor would find no test by that name).
    @Test func runTestWithAProcessIdThrowsInvalidArgument() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(
            processes: ["queue": ProcessConfig(command: "run-queue")]
        )
        let id = ManagedProcessID.string(projectId: project.id, name: "queue", isTest: false)
        await #expect {
            _ = try await router.call("run_test", arguments: ["id": .string(id)])
        } throws: { error in
            guard case MCPToolError.invalidArgument = error else { return false }
            return true
        }
    }

    @Test func runTestUnknownIdThrows() async throws {
        let (router, _, project, _, _) = try makeManagedRouter()
        let id = ManagedProcessID.string(projectId: project.id, name: "ghost", isTest: true)
        await #expect(throws: MCPToolError.unknownManagedProcess(id)) {
            _ = try await router.call("run_test", arguments: ["id": .string(id)])
        }
    }

    // MARK: - Waiting for tests (GET /tests/wait)

    @Test func waitForTestsReturnsTheRowOnceTheTestFinishes() async throws {
        let (router, _, project, _, testLauncher) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let id = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        _ = try await router.call("run_test", arguments: ["id": .string(id)])
        let waiting = Task { @MainActor in await router.waitForTests(query: [("id", id)]) }
        for _ in 0..<20 { await Task.yield() }
        testLauncher.last.onExit(0)
        let response = await waiting.value
        #expect(response.status == 200)
        #expect(response.body["done"]?.boolValue == true)
        let row = response.body["tests"]?.arrayValue?.first
        #expect(row?["id"]?.stringValue == id)
        #expect(row?["name"]?.stringValue == "phpunit")
        #expect(row?["type"]?.stringValue == "test")
        #expect(row?["status"]?.stringValue == "finished")
        #expect(row?["started"] == nil) // the list_tests shape, not the run tools'
    }

    @Test func waitForTestsReportsAFailureWithItsExitCode() async throws {
        let (router, _, project, _, testLauncher) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let id = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        _ = try await router.call("run_test", arguments: ["id": .string(id)])
        testLauncher.last.onExit(3)
        let response = await router.waitForTests(query: [("id", id)])
        #expect(response.status == 422)
        #expect(response.body["tests"]?.arrayValue?.first?["exit_code"]?.intValue == 3)
    }

    @Test func waitForTestsTimesOutWithTheCurrentStatuses() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let id = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        _ = try await router.call("run_test", arguments: ["id": .string(id)])
        let response = await router.waitForTests(query: [("id", id), ("timeout", "0")])
        #expect(response.status == 504)
        #expect(response.body["done"]?.boolValue == false)
        #expect(response.body["tests"]?.arrayValue?.first?["status"]?.stringValue == "running")
    }

    @Test func waitForTestsReturnsAnIdleTestAtOnceAsNotDone() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let id = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        let response = await router.waitForTests(query: [("id", id)])
        #expect(response.status == 409)
        #expect(response.body["done"]?.boolValue == false)
        #expect(response.body["tests"]?.arrayValue?.first?["status"]?.stringValue == "idle")
    }

    @Test func waitForTestsRejectsAnUnknownIdWith404() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        let known = ManagedProcessID.string(projectId: project.id, name: "phpunit", isTest: true)
        let ghost = ManagedProcessID.string(projectId: project.id, name: "ghost", isTest: true)
        let response = await router.waitForTests(query: [("id", known), ("id", ghost)])
        #expect(response.status == 404)
        #expect(response.body["unknown_ids"] == .array([.string(ghost)]))
        #expect(response.body["error"]?.stringValue?.isEmpty == false)
    }

    @Test func waitForTestsRejectsAProcessIdWith400() async throws {
        let (router, _, project, _, _) = try makeManagedRouter(processes: ["queue": ProcessConfig(command: "run-queue")])
        let id = ManagedProcessID.string(projectId: project.id, name: "queue", isTest: false)
        let response = await router.waitForTests(query: [("id", id)])
        #expect(response.status == 400)
        #expect(response.body["error"]?.stringValue?.contains("not a test") == true)
    }

    @Test func runToolDescriptionsPointAtTheWaitEndpoint() throws {
        let (router, _, _, _, _) = try makeManagedRouter()
        let descriptions = Dictionary(uniqueKeysWithValues: router.toolDescriptors().map { ($0.name, $0.description) })
        #expect(descriptions["run_test"]?.contains("/tests/wait") == true)
        #expect(descriptions["run_all_tests"]?.contains("/tests/wait") == true)
    }

    @Test func runAllTestsRunsEveryTestInTheWorkspace() async throws {
        let (router, _, project, _, testLauncher) = try makeManagedRouter(
            tests: ["phpunit": TestConfig(command: "phpunit"), "phpstan": TestConfig(command: "phpstan")]
        )
        let result = try await router.call(
            "run_all_tests", arguments: ["project_id": .string(project.id.uuidString)]
        )
        #expect(testLauncher.launches.map(\.command).sorted() == ["phpstan", "phpunit"])
        let items = result["tests"]?.arrayValue ?? []
        #expect(items.compactMap { $0["name"]?.stringValue }.sorted() == ["phpstan", "phpunit"])
        #expect(items.allSatisfy { $0["running"]?.boolValue == true })
        #expect(items.allSatisfy { $0["started"]?.boolValue == true })
    }

    @Test func runAllTestsUsesSelectedWorkspaceWhenProjectIdOmitted() async throws {
        let (router, _, project, _, testLauncher) = try makeManagedRouter(
            tests: ["phpunit": TestConfig(command: "phpunit")]
        )
        _ = try await router.call("select_project", arguments: ["project_id": .string(project.id.uuidString)])
        _ = try await router.call("run_all_tests", arguments: [:])
        #expect(testLauncher.launches.count == 1)
    }

    @Test func runAllTestsWithoutProjectOrSelectionThrowsMissingArgument() async throws {
        let (router, _, _, _, _) = try makeManagedRouter(tests: ["phpunit": TestConfig(command: "phpunit")])
        await #expect(throws: MCPToolError.missingArgument("project_id")) {
            _ = try await router.call("run_all_tests", arguments: [:])
        }
    }
}

/// A git provider with an owner and a repository, so the issue and pull request
/// links resolve, which `FakeGitInfoProvider` leaves out.
private final class DetailGitInfoProvider: GitInfoProviding, @unchecked Sendable {
    let sync: GitSync
    let prNumber: Int?
    let checks: ChecksSummary?

    init(sync: GitSync, prNumber: Int?, checks: ChecksSummary?) {
        self.sync = sync
        self.prNumber = prNumber
        self.checks = checks
    }

    func gitSync(for folder: URL) async -> GitSync? { sync }
    func pullRequestNumber(for folder: URL, branch: String) async -> Int? { prNumber }
    func ciChecks(for folder: URL, prNumber: Int) async -> ChecksSummary? { checks }
}
