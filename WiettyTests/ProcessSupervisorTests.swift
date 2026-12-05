import Foundation
import Testing
import WiettyCore
@testable import Wietty

@MainActor
@Suite struct ProcessSupervisorTests {
    let dir = URL(fileURLWithPath: "/tmp")
    let pid = UUID()

    private func config(_ procs: [String: ProcessConfig]) -> WorkspaceConfig {
        WorkspaceConfig(name: nil, agents: [], terminals: [], processes: procs)
    }

    @Test func foldsWorkspaceShellInitInAheadOfTheProcessOwnLines() {
        let launcher = FakeProcessLauncher()
        let sup = ProcessSupervisor(launcher: launcher)
        let config = WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: ["fork": ProcessConfig(command: "fork", autoStart: true, shellInit: ["source ~/bin/env.sh"])],
            shellInit: ["export PATH=$HOME/bin:$PATH"]
        )
        sup.apply(config, projectId: pid, directory: dir)
        #expect(launcher.last.command == "export PATH=$HOME/bin:$PATH\nsource ~/bin/env.sh\nfork")
    }

    @Test func aChangedWorkspaceShellInitReachesAnAlreadyKnownProcess() {
        let launcher = FakeProcessLauncher()
        let sup = ProcessSupervisor(launcher: launcher)
        func config(_ lines: [String]) -> WorkspaceConfig {
            WorkspaceConfig(
                name: nil, agents: [], terminals: [],
                processes: ["fork": ProcessConfig(command: "fork")],
                shellInit: lines
            )
        }
        sup.apply(config(["export A=1"]), projectId: pid, directory: dir)
        sup.apply(config(["export A=2"]), projectId: pid, directory: dir)
        sup.process(projectId: pid, name: "fork")?.start()
        #expect(launcher.last.command == "export A=2\nfork")
    }

    @Test func applyAddsProcessesSortedByName() {
        let sup = ProcessSupervisor(launcher: FakeProcessLauncher())
        sup.apply(config(["zeta": ProcessConfig(command: "z"), "alpha": ProcessConfig(command: "a")]), projectId: pid, directory: dir)
        #expect(sup.processes(for: pid).map(\.name) == ["alpha", "zeta"])
    }

    @Test func autoStartLaunchesOnApply() {
        let launcher = FakeProcessLauncher()
        let sup = ProcessSupervisor(launcher: launcher)
        sup.apply(config(["npm": ProcessConfig(command: "npm run dev", autoStart: true)]), projectId: pid, directory: dir)
        #expect(launcher.launches.map(\.command).contains("npm run dev"))
        #expect(sup.process(projectId: pid, name: "npm")?.state == .running)
    }

    @Test func removingDefinitionDropsIdleProcess() {
        let sup = ProcessSupervisor(launcher: FakeProcessLauncher())
        sup.apply(config(["a": ProcessConfig(command: "a")]), projectId: pid, directory: dir)
        sup.apply(config([:]), projectId: pid, directory: dir)
        #expect(sup.processes(for: pid).isEmpty)
    }

    @Test func removingDefinitionOrphansRunningProcess() {
        let sup = ProcessSupervisor(launcher: FakeProcessLauncher())
        sup.apply(config(["a": ProcessConfig(command: "a", autoStart: true)]), projectId: pid, directory: dir)
        sup.apply(config([:]), projectId: pid, directory: dir)
        #expect(sup.process(projectId: pid, name: "a")?.state == .orphaned)
    }

    /// Main actor turns until the condition holds, failing after ten seconds. What it
    /// waits for is a change the supervisor makes on its own, a turn or more after the
    /// exit that causes it.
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

    @Test func anOrphanThatStopsLeavesTheSupervisorWithoutAnotherApply() async throws {
        let launcher = FakeProcessLauncher()
        let sup = ProcessSupervisor(launcher: launcher)
        sup.apply(config(["a": ProcessConfig(command: "a", autoStart: true), "b": ProcessConfig(command: "b")]),
                  projectId: pid, directory: dir)
        sup.apply(config(["b": ProcessConfig(command: "b")]), projectId: pid, directory: dir)
        let orphan = try #require(sup.process(projectId: pid, name: "a"))
        #expect(orphan.state == .orphaned)
        #expect(sup.isOrphan(orphan))

        launcher.last.onExit(0)
        await until("the orphan leaving") { sup.process(projectId: pid, name: "a") == nil }
        #expect(sup.processes(for: pid).map(\.name) == ["b"])
        #expect(!sup.isOrphan(orphan))
    }

    @Test func anOrphanWhoseDefinitionReturnsBeforeItStopsStaysAndIsNoOrphan() throws {
        let launcher = FakeProcessLauncher()
        let sup = ProcessSupervisor(launcher: launcher)
        let a = config(["a": ProcessConfig(command: "a", autoStart: true)])
        sup.apply(a, projectId: pid, directory: dir)
        sup.apply(config([:]), projectId: pid, directory: dir)
        let process = try #require(sup.process(projectId: pid, name: "a"))
        #expect(sup.isOrphan(process))

        sup.apply(a, projectId: pid, directory: dir)
        #expect(sup.process(projectId: pid, name: "a") === process)
        #expect(!sup.isOrphan(process))
        #expect(process.state == .running)
        #expect(launcher.launches.count == 1)

        // The watch that would have dropped it is gone with the orphan's mark, and it
        // is the only thing that drops a process between two applies, so the exit
        // leaves the process where it is.
        launcher.last.onExit(0)
        #expect(process.state == .finished)
        #expect(sup.process(projectId: pid, name: "a") === process)
    }

    @Test func anOrphanOfARemovedWorkspaceIsNoOrphanAnyMore() throws {
        let launcher = FakeProcessLauncher()
        let sup = ProcessSupervisor(launcher: launcher)
        sup.apply(config(["a": ProcessConfig(command: "a", autoStart: true)]), projectId: pid, directory: dir)
        sup.apply(config([:]), projectId: pid, directory: dir)
        let orphan = try #require(sup.process(projectId: pid, name: "a"))
        sup.removeWorkspace(pid)
        #expect(!sup.isOrphan(orphan))
        #expect(sup.processes(for: pid).isEmpty)
    }

    @Test func daemonAlreadyUpSkipsAutoStart() {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["probe"] = 0 // status says up
        let sup = ProcessSupervisor(launcher: launcher)
        let daemon = ProcessConfig(command: "start", kind: .daemon, stop: "stop", status: "probe", autoStart: true)
        sup.apply(config(["d": daemon]), projectId: pid, directory: dir)
        #expect(!launcher.launches.map(\.command).contains("start"))
        #expect(sup.process(projectId: pid, name: "d")?.state == .running)
    }

    @Test func applyThreadsVariablesIntoLaunchEnvironment() {
        let launcher = FakeProcessLauncher()
        let sup = ProcessSupervisor(launcher: launcher)
        sup.apply(
            config(["npm": ProcessConfig(command: "npm run dev", autoStart: true)]),
            projectId: pid, directory: dir,
            variables: { ["WIETTY_WORKSPACE_PATH": "/repos/app"] }
        )
        #expect(launcher.last.environment["WIETTY_WORKSPACE_PATH"] == "/repos/app")
    }

    @Test func removeWorkspaceRunsDaemonStopCommand() {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["up"] = 0
        let sup = ProcessSupervisor(launcher: launcher)
        let daemon = ProcessConfig(command: "up", kind: .daemon, stop: "down", autoStart: true)
        sup.apply(config(["d": daemon]), projectId: pid, directory: dir)
        #expect(sup.process(projectId: pid, name: "d")?.state == .running)
        sup.removeWorkspace(pid)
        #expect(launcher.launches.map(\.command).contains("down"))
        #expect(sup.processes(for: pid).isEmpty)
    }
}
