import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The six `job.*` methods, through `handle`, on supervisors with a fake launcher.
@MainActor
@Suite struct ControlDispatcherJobsTests {
    private struct World {
        let dispatcher: ControlDispatcher
        let store: ProjectStore
        let launcher: FakeProcessLauncher
        let workspace: UUID
    }

    private func make(processes: [String: ProcessConfig] = [:], tests: [String: TestConfig] = [:],
                      checks: [String: CheckConfig] = [:]) throws -> World {
        let launcher = FakeProcessLauncher()
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(), gitProvider: FakeGitInfoProvider(),
                                 processSupervisor: ProcessSupervisor(launcher: launcher),
                                 testSupervisor: TestSupervisor(launcher: launcher),
                                 checkSupervisor: CheckSupervisor(launcher: launcher))
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = try store.addProject(url: folder)
        let config = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: processes,
                                     tests: tests, checks: checks)
        store.processes.apply(config, projectId: project.id, directory: folder)
        store.testSupervisor.apply(config, projectId: project.id, directory: folder)
        store.checkSupervisor.apply(config, projectId: project.id, directory: folder)
        return World(dispatcher: ControlDispatcher(store: store), store: store,
                     launcher: launcher, workspace: project.id)
    }

    /// One of each kind, named alike for the three.
    private func makeAll() throws -> World {
        try make(processes: ["web": ProcessConfig(command: "serve", kind: .longRunning)],
                 tests: ["unit": TestConfig(command: "run-unit")],
                 checks: ["lint": CheckConfig(command: "run-lint")])
    }

    private static let names: [JobKind: String] = [.process: "web", .test: "unit", .check: "lint"]
    private static let commands: [JobKind: String] = [.process: "serve", .test: "run-unit", .check: "run-lint"]

    private func ref(_ world: World, _ kind: JobKind, name: String? = nil) -> JobRef {
        JobRef(workspace: world.workspace, kind: kind, name: name ?? Self.names[kind]!)
    }

    private func call<T: Encodable>(_ world: World, _ method: String, _ params: T) async throws
        -> Result<Data, ControlError> {
        await world.dispatcher.handle(method: method, params: try ControlJSON.encode(params))
    }

    private func expectEmpty(_ result: Result<Data, ControlError>,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        switch result {
        case let .success(data): #expect(data == ControlJSON.emptyObject, sourceLocation: sourceLocation)
        case let .failure(error):
            Issue.record("answered \(error.code): \(error.message)", sourceLocation: sourceLocation)
        }
    }

    private func expectError(_ result: Result<Data, ControlError>, _ code: String, _ message: String,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        guard case let .failure(error) = result else {
            Issue.record("answered a result where an error was expected", sourceLocation: sourceLocation)
            return
        }
        #expect(error.code == code, sourceLocation: sourceLocation)
        #expect(error.message == message, sourceLocation: sourceLocation)
    }

    private func launches(_ world: World, of kind: JobKind) -> [FakeLaunch] {
        world.launcher.launches.filter { $0.command == Self.commands[kind] }
    }

    // MARK: job.start

    @Test(arguments: JobKind.allCases)
    func startLaunchesTheDefinition(kind: JobKind) async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, kind)))
        #expect(launches(world, of: kind).count == 1)
        #expect(world.dispatcher.job(ref(world, kind))?.state == .running)
    }

    @Test(arguments: JobKind.allCases)
    func startingTwiceIsInvalidTheSecondTime(kind: JobKind) async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, kind)))
        expectError(try await call(world, ControlMethod.jobStart, ref(world, kind)),
                    "invalid", "It is already running.")
        #expect(launches(world, of: kind).count == 1)
    }

    @Test func aCheckStartedByRunNowForgetsItsCache() async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, .check)))
        launches(world, of: .check)[0].onExit(0)
        // A finished check starts again: a start always runs.
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, .check)))
        #expect(launches(world, of: .check).count == 2)
    }

    @Test func aProcessNamingAnUnsetVariableAnswersEmptyAndEndsFailed() async throws {
        let world = try make(processes: ["bad": ProcessConfig(command: "echo $WIETTY_NO_SUCH_VARIABLE",
                                                              kind: .shortRunning)])
        let job = JobRef(workspace: world.workspace, kind: .process, name: "bad")
        expectEmpty(try await call(world, ControlMethod.jobStart, job))
        #expect(world.dispatcher.job(job)?.state == .failed(-1))
        #expect(world.launcher.launches.isEmpty)
        #expect(world.dispatcher.job(job)?.log.lines.first?.hasPrefix("Blocked:") == true)
    }

    // MARK: job.stop

    @Test(arguments: JobKind.allCases)
    func stopSignalsARunningJob(kind: JobKind) async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, kind)))
        expectEmpty(try await call(world, ControlMethod.jobStop, ref(world, kind)))
        #expect(world.dispatcher.job(ref(world, kind))?.state == .stopping)
        #expect(launches(world, of: kind)[0].handle.signals == [SIGINT])
        launches(world, of: kind)[0].onExit(130)
        #expect(world.dispatcher.job(ref(world, kind))?.state == .idle)
    }

    @Test(arguments: JobKind.allCases)
    func stopOfSomethingNotRunningAnswersEmptyAndChangesNothing(kind: JobKind) async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStop, ref(world, kind)))
        #expect(world.dispatcher.job(ref(world, kind))?.state == .idle)
        #expect(world.launcher.launches.isEmpty)
    }

    // MARK: job.restart

    @Test func restartRelaunchesAProcessThatIsNotRunning() async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobRestart, ref(world, .process)))
        #expect(launches(world, of: .process).count == 1)
        #expect(world.dispatcher.job(ref(world, .process))?.state == .running)
    }

    @Test func restartBringsARunningProcessDownAndUpAgain() async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, .process)))
        expectEmpty(try await call(world, ControlMethod.jobRestart, ref(world, .process)))
        #expect(launches(world, of: .process)[0].handle.signals == [SIGINT])
        launches(world, of: .process)[0].onExit(130)
        #expect(launches(world, of: .process).count == 2)
        #expect(world.dispatcher.job(ref(world, .process))?.state == .running)
    }

    @Test(arguments: [JobKind.test, JobKind.check])
    func restartOfATestOrACheckIsInvalid(kind: JobKind) async throws {
        let world = try makeAll()
        expectError(try await call(world, ControlMethod.jobRestart, ref(world, kind)),
                    "invalid", "Only a process can be restarted.")
        #expect(world.launcher.launches.isEmpty)
    }

    // MARK: job.kill

    @Test(arguments: JobKind.allCases)
    func killSendsSigkill(kind: JobKind) async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, kind)))
        expectEmpty(try await call(world, ControlMethod.jobKill, ref(world, kind)))
        #expect(launches(world, of: kind)[0].handle.signals == [SIGKILL])
    }

    // MARK: job.clear_log

    @Test(arguments: JobKind.allCases)
    func clearLogEmptiesTheLogAndKeepsTheNumbers(kind: JobKind) async throws {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, kind)))
        launches(world, of: kind)[0].onOutput("one\ntwo\n")
        let job = try #require(world.dispatcher.job(ref(world, kind)))
        let end = job.log.end
        #expect(end >= 2)
        expectEmpty(try await call(world, ControlMethod.jobClearLog, ref(world, kind)))
        #expect(job.log.lines.isEmpty)
        #expect(job.log.end == end)
        #expect(job.state == .running)
    }

    // MARK: An orphan

    /// The process `web` started, then its definition removed while it runs, so it is
    /// kept as an orphan.
    private func makeOrphan() async throws -> World {
        let world = try makeAll()
        expectEmpty(try await call(world, ControlMethod.jobStart, ref(world, .process)))
        let project = try #require(world.store.projects.first { $0.id == world.workspace })
        let rest = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: [:],
                                   tests: ["unit": TestConfig(command: "run-unit")],
                                   checks: ["lint": CheckConfig(command: "run-lint")])
        world.store.processes.apply(rest, projectId: world.workspace, directory: project.url)
        #expect(world.dispatcher.job(ref(world, .process))?.state == .orphaned)
        return world
    }

    private func until(_ what: String, sourceLocation: SourceLocation = #_sourceLocation,
                       _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("never came: \(what)", sourceLocation: sourceLocation)
                return
            }
            await Task.yield()
        }
    }

    @Test(arguments: [ControlMethod.jobStart, ControlMethod.jobRestart])
    func startingOrRestartingARunningOrphanIsInvalidAndLaunchesNothing(method: String) async throws {
        let world = try await makeOrphan()
        expectError(try await call(world, method, ref(world, .process)),
                    "invalid", "It is no longer in wietty.json.")
        #expect(launches(world, of: .process).count == 1)
        #expect(launches(world, of: .process)[0].handle.signals.isEmpty)
        #expect(world.dispatcher.job(ref(world, .process))?.state == .orphaned)
    }

    @Test func stopOfAnOrphanStopsItAndThenItGoes() async throws {
        let world = try await makeOrphan()
        expectEmpty(try await call(world, ControlMethod.jobStop, ref(world, .process)))
        #expect(launches(world, of: .process)[0].handle.signals == [SIGINT])
        // A restart while it stops would relaunch it once the teardown settles.
        expectError(try await call(world, ControlMethod.jobRestart, ref(world, .process)),
                    "invalid", "It is no longer in wietty.json.")
        launches(world, of: .process)[0].onExit(130)
        await until("the orphan leaving") { world.dispatcher.job(ref(world, .process)) == nil }
        #expect(launches(world, of: .process).count == 1)
        expectError(try await call(world, ControlMethod.jobStart, ref(world, .process)),
                    "not-found", "No such process.")
    }

    @Test func killAndClearLogStillReachAnOrphan() async throws {
        let world = try await makeOrphan()
        launches(world, of: .process)[0].onOutput("one\n")
        expectEmpty(try await call(world, ControlMethod.jobClearLog, ref(world, .process)))
        #expect(world.dispatcher.job(ref(world, .process))?.log.lines.isEmpty == true)
        expectEmpty(try await call(world, ControlMethod.jobKill, ref(world, .process)))
        #expect(launches(world, of: .process)[0].handle.signals == [SIGKILL])
    }

    // MARK: job.run_all_tests

    @Test func runAllTestsCountsOnlyTheTestsThatStarted() async throws {
        let world = try make(tests: ["a": TestConfig(command: "ta"), "b": TestConfig(command: "tb"),
                                     "c": TestConfig(command: "tc")])
        expectEmpty(try await call(world, ControlMethod.jobStart,
                                   JobRef(workspace: world.workspace, kind: .test, name: "b")))
        let result = try await call(world, ControlMethod.jobRunAllTests,
                                    WorkspaceJobsParams(workspace: world.workspace))
        guard case let .success(data) = result else { Issue.record("failed: \(result)"); return }
        #expect(try ControlJSON.decode(RunAllTestsResult.self, from: data) == RunAllTestsResult(started: 2))
        #expect(world.launcher.launches.map(\.command).sorted() == ["ta", "tb", "tc"])
    }

    @Test func runAllTestsOfAWorkspaceWithNoTestsStartsNone() async throws {
        let world = try make()
        guard case let .success(data) = try await call(world, ControlMethod.jobRunAllTests,
                                                       WorkspaceJobsParams(workspace: world.workspace))
        else { Issue.record("failed"); return }
        #expect(try ControlJSON.decode(RunAllTestsResult.self, from: data).started == 0)
    }

    // MARK: Errors

    nonisolated private static let methods = [ControlMethod.jobStart, ControlMethod.jobStop, ControlMethod.jobRestart,
                                  ControlMethod.jobKill, ControlMethod.jobClearLog]

    @Test(arguments: methods)
    func anUnknownWorkspaceIsNotFound(method: String) async throws {
        let world = try makeAll()
        let unknown = JobRef(workspace: UUID(), kind: .process, name: "web")
        expectError(try await call(world, method, unknown), "not-found", "No such workspace.")
    }

    @Test func runAllTestsOfAnUnknownWorkspaceIsNotFound() async throws {
        let world = try makeAll()
        expectError(try await call(world, ControlMethod.jobRunAllTests, WorkspaceJobsParams(workspace: UUID())),
                    "not-found", "No such workspace.")
    }

    @Test(arguments: methods, JobKind.allCases)
    func anUnknownNameIsNotFoundInTheKindsOwnWords(method: String, kind: JobKind) async throws {
        let world = try makeAll()
        let words: [JobKind: String] = [.process: "No such process.", .test: "No such test.",
                                        .check: "No such check."]
        let result = try await call(world, method, ref(world, kind, name: "secret-name"))
        expectError(result, "not-found", words[kind]!)
        if case let .failure(error) = result { #expect(!error.message.contains("secret-name")) }
        #expect(world.launcher.launches.isEmpty)
    }

    @Test(arguments: methods + [ControlMethod.jobRunAllTests])
    func paramsThatDoNotDecodeAreInvalid(method: String) async throws {
        let world = try makeAll()
        for body in ["{}", "[]", "null",
                     #"{"workspace":"\#(world.workspace)","kind":"daemon","name":"web"}"#] {
            // Only a kind that is not one of the three is wrong for a ref and right for
            // run_all_tests, whose params ignore what they do not name.
            if method == ControlMethod.jobRunAllTests, body.contains("daemon") { continue }
            let result = await world.dispatcher.handle(method: method, params: Data(body.utf8))
            expectError(result, "invalid", "The parameters are missing or malformed.")
        }
        #expect(world.launcher.launches.isEmpty)
    }

    @Test func aCommandInTheParamsIsNotRead() async throws {
        let world = try makeAll()
        let body = #"{"workspace":"\#(world.workspace)","kind":"process","name":"web","command":"rm -rf /"}"#
        expectEmpty(await world.dispatcher.handle(method: ControlMethod.jobStart, params: Data(body.utf8)))
        #expect(world.launcher.launches.map(\.command) == ["serve"])
    }

    // MARK: job(_:)

    @Test func jobResolvesWhatARefNamesAndNothingElse() throws {
        let world = try makeAll()
        for kind in JobKind.allCases {
            #expect(world.dispatcher.job(ref(world, kind))?.name == Self.names[kind])
            #expect(world.dispatcher.job(ref(world, kind, name: "nope")) == nil)
            #expect(world.dispatcher.job(JobRef(workspace: UUID(), kind: kind, name: Self.names[kind]!)) == nil)
        }
        // A name of one kind is not found under another.
        #expect(world.dispatcher.job(ref(world, .test, name: "web")) == nil)
    }
}
