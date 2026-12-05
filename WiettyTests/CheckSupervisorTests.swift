import Foundation
import Observation
import Testing
import WiettyCore
@testable import Wietty

/// Every run of a workspace's `checks`: one `ManagedProcess` per check, started by
/// the scheduled freshness pass and by Run now alike, whose end records the result
/// the `!` marker reads. The watch-file cache is the store's (`FreshnessService`'s
/// rule), not this type's.
@MainActor
@Suite struct CheckSupervisorTests {
    let dir = URL(fileURLWithPath: "/tmp")
    let pid = UUID()

    private func config(_ checks: [String: CheckConfig]) -> WorkspaceConfig {
        WorkspaceConfig(name: nil, agents: [], terminals: [], checks: checks)
    }

    @Test func applyAddsChecksSortedByName() {
        let sup = CheckSupervisor(launcher: FakeProcessLauncher())
        sup.apply(config(["zeta": CheckConfig(command: "z"), "alpha": CheckConfig(command: "a")]),
                  projectId: pid, directory: dir)
        #expect(sup.checks(for: pid).map(\.name) == ["alpha", "zeta"])
    }

    @Test func applyUpdatesAndDropsDefinitions() {
        let sup = CheckSupervisor(launcher: FakeProcessLauncher())
        sup.apply(config(["a": CheckConfig(command: "a"), "b": CheckConfig(command: "b")]),
                  projectId: pid, directory: dir)
        sup.apply(config(["a": CheckConfig(command: "a2")]), projectId: pid, directory: dir)
        #expect(sup.checks(for: pid).map(\.name) == ["a"])
        #expect(sup.check(projectId: pid, name: "a")?.config.command == "a2")
    }

    @Test func checksDoNotAutoStart() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["lint": CheckConfig(command: "lint")]), projectId: pid, directory: dir)
        #expect(launcher.launches.isEmpty)
        #expect(sup.check(projectId: pid, name: "lint")?.state == .idle)
    }

    @Test func runStartsOneCheck() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["lint": CheckConfig(command: "composer lint")]), projectId: pid, directory: dir)
        #expect(sup.run(projectId: pid, name: "lint") == true)
        #expect(launcher.launches.map(\.command).contains("composer lint"))
        #expect(sup.check(projectId: pid, name: "lint")?.state == .running)
    }

    @Test func runReportsWhetherItStartedTheCheck() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["lint": CheckConfig(command: "lint")]), projectId: pid, directory: dir)
        #expect(sup.run(projectId: pid, name: "lint") == true)
        #expect(sup.run(projectId: pid, name: "lint") == false) // already in flight
        #expect(sup.run(projectId: pid, name: "ghost") == false) // no such check
        #expect(launcher.launches.count == 1)
    }

    @Test func foldsWorkspaceShellInitInAheadOfTheCommand() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        let config = WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            checks: ["lint": CheckConfig(command: "composer lint")],
            shellInit: ["export PATH=$HOME/bin:$PATH"]
        )
        sup.apply(config, projectId: pid, directory: dir)
        sup.run(projectId: pid, name: "lint")
        #expect(launcher.last.command == "export PATH=$HOME/bin:$PATH\ncomposer lint")
    }

    /// `apply` runs on every config change, so re-applying the same file must not
    /// accumulate the workspace-wide lines.
    @Test func reapplyingTheSameConfigDoesNotAccumulateTheWorkspacePrelude() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        let config = WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            checks: ["lint": CheckConfig(command: "lint")],
            shellInit: ["export A=1"]
        )
        sup.apply(config, projectId: pid, directory: dir)
        sup.apply(config, projectId: pid, directory: dir)
        sup.run(projectId: pid, name: "lint")
        #expect(launcher.last.command == "export A=1\nlint")
    }

    @Test func applyKillsARunningCheckWhenItsDefinitionIsDropped() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["a": CheckConfig(command: "a"), "b": CheckConfig(command: "b")]),
                  projectId: pid, directory: dir)
        sup.run(projectId: pid, name: "b")
        #expect(sup.check(projectId: pid, name: "b")?.state == .running)
        sup.apply(config(["a": CheckConfig(command: "a")]), projectId: pid, directory: dir)
        #expect(launcher.last.handle.signals.contains(SIGKILL))
        #expect(sup.checks(for: pid).map(\.name) == ["a"])
    }

    @Test func removeWorkspaceKillsRunningChecksAndDropsThem() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["a": CheckConfig(command: "run")]), projectId: pid, directory: dir)
        sup.run(projectId: pid, name: "a")
        #expect(sup.check(projectId: pid, name: "a")?.state == .running)
        sup.removeWorkspace(pid)
        #expect(launcher.last.handle.signals.contains(SIGKILL))
        #expect(sup.checks(for: pid).isEmpty)
    }

    // MARK: Results

    /// Starts a `runAndWait` and returns its task once the check has launched, so
    /// the test can script the run's output and exit through the fake.
    private func startWaiting(_ sup: CheckSupervisor, _ launcher: FakeProcessLauncher,
                              name: String) async -> Task<FreshnessResult?, Never> {
        let before = launcher.launches.count
        let task = Task { await sup.runAndWait(projectId: pid, name: name) }
        while launcher.launches.count == before { await Task.yield() }
        return task
    }

    @Test func anExitOfZeroRecordsAPassWithTheLogAsDetail() async throws {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["behind": CheckConfig(command: "check", message: "git pull")]),
                  projectId: pid, directory: dir)
        let task = await startWaiting(sup, launcher, name: "behind")
        launcher.last.onOutput("up to date\n")
        launcher.last.onExit(0)
        let result = try #require(await task.value)
        #expect(result == FreshnessResult(name: "behind", actionNeeded: false,
                                          message: "git pull", detail: "up to date"))
        #expect(sup.result(projectId: pid, name: "behind") == result)
    }

    @Test func aNonZeroExitRecordsActionNeededWithEveryLineOfTheLog() async throws {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["behind": CheckConfig(command: "check", message: "git pull")]),
                  projectId: pid, directory: dir)
        let task = await startWaiting(sup, launcher, name: "behind")
        launcher.last.onOutput("\n3 commits behind\nfrom stderr too\n\n")
        launcher.last.onExit(1)
        let result = try #require(await task.value)
        #expect(result.actionNeeded)
        #expect(result.message == "git pull")
        #expect(result.detail == "3 commits behind\nfrom stderr too")
    }

    // MARK: The detail's bound

    /// The run's output, one line per number, ended and exited with `code`, and the
    /// result it recorded.
    private func detail(after output: String, code: Int32 = 1) async throws -> String {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["long": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        let task = await startWaiting(sup, launcher, name: "long")
        launcher.last.onOutput(output)
        launcher.last.onExit(code)
        return try #require(await task.value).detail
    }

    @Test func theDetailIsTheLastHundredLinesOfTheRun() async throws {
        #expect(CheckSupervisor.detailLineLimit == 100)
        let output = (1...300).map { "line \($0)\n" }.joined()
        let detail = try await detail(after: output)
        #expect(detail == (201...300).map { "line \($0)" }.joined(separator: "\n"))
    }

    /// Lines of three byte characters, so a cut at a fixed number of bytes from the
    /// end would land inside one unless it is kept to a character's edge.
    @Test func theDetailIsAtMostSixteenKibibytesAndEndsWithTheLastLine() async throws {
        #expect(CheckSupervisor.detailByteLimit == 16 * 1024)
        let lines = (1...100).map { String(repeating: "€", count: 333) + " \($0)" }
        let detail = try await detail(after: lines.joined(separator: "\n") + "\n")
        #expect(detail.utf8.count <= CheckSupervisor.detailByteLimit)
        #expect(detail.utf8.count > CheckSupervisor.detailByteLimit - 4)
        #expect(detail.hasSuffix("\n" + lines[99]))
        #expect(!detail.unicodeScalars.contains("\u{FFFD}"))
        #expect(detail.unicodeScalars.first == "€")
    }

    @Test func aShortRunsDetailIsItsWholeTrimmedLog() async throws {
        let detail = try await detail(after: "\n  one\ntwo  \n\n", code: 0)
        #expect(detail == "one\ntwo")
    }

    /// With no message set, the check's name stands in, so the popover never shows a
    /// blank instruction.
    @Test func anEmptyMessageFallsBackToTheName() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 2
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["npm": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        let result = try #require(await sup.runAndWait(projectId: pid, name: "npm"))
        #expect(result.message == "npm")
    }

    /// A launch that fails ends the run failed, which is a result like any other.
    @Test func aLaunchThatFailsRecordsActionNeeded() async throws {
        let launcher = FakeProcessLauncher()
        launcher.failingCommands = ["check"]
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["c": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        let result = try #require(await sup.runAndWait(projectId: pid, name: "c"))
        #expect(result.actionNeeded)
        #expect(result.detail.isEmpty)
    }

    /// Every run starts from an empty log, so the log and the detail are the output
    /// of the last run only.
    @Test func everyRunClearsTheLog() async throws {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["c": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        let first = await startWaiting(sup, launcher, name: "c")
        launcher.last.onOutput("first run\n")
        launcher.last.onExit(1)
        _ = await first.value
        let second = await startWaiting(sup, launcher, name: "c")
        #expect(sup.check(projectId: pid, name: "c")?.log.lines.isEmpty == true)
        launcher.last.onOutput("second run\n")
        launcher.last.onExit(1)
        let result = try #require(await second.value)
        #expect(result.detail == "second run")
        #expect(sup.check(projectId: pid, name: "c")?.log.lines.filter { !$0.isEmpty } == ["second run"])
    }

    /// A run stopped before it ended says nothing about the workspace, so the result
    /// of the run before it stands.
    @Test func aCancelledRunKeepsTheEarlierResult() async throws {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["c": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        let first = await startWaiting(sup, launcher, name: "c")
        launcher.last.onOutput("behind\n")
        launcher.last.onExit(1)
        let earlier = try #require(await first.value)

        let second = await startWaiting(sup, launcher, name: "c")
        sup.check(projectId: pid, name: "c")?.stop()
        launcher.last.onExit(130)
        #expect(await second.value == nil)
        #expect(sup.check(projectId: pid, name: "c")?.state == .idle)
        #expect(sup.result(projectId: pid, name: "c") == earlier)
    }

    /// A check already in flight is not started again, and `runAndWait` says so at
    /// once rather than waiting on someone else's run.
    @Test func runAndWaitAnswersNilForARunInFlight() async {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["c": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        #expect(sup.run(projectId: pid, name: "c"))
        #expect(await sup.runAndWait(projectId: pid, name: "c") == nil)
        #expect(await sup.runAndWait(projectId: pid, name: "ghost") == nil)
        #expect(launcher.launches.count == 1)
    }

    /// A run refused because it is in flight leaves the log of the run alone.
    @Test func aRefusedRunDoesNotClearTheLog() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["c": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        sup.run(projectId: pid, name: "c")
        launcher.last.onOutput("halfway\n")
        #expect(sup.run(projectId: pid, name: "c") == false)
        #expect(sup.check(projectId: pid, name: "c")?.log.lines.first == "halfway")
    }

    @Test func aRemovedDefinitionTakesItsResultWithIt() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["a"] = 1
        launcher.immediateExit["b"] = 0
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["a": CheckConfig(command: "a"), "b": CheckConfig(command: "b")]),
                  projectId: pid, directory: dir)
        _ = await sup.runAndWait(projectId: pid, name: "a")
        _ = await sup.runAndWait(projectId: pid, name: "b")
        #expect(sup.results(for: pid).map(\.name) == ["a", "b"])

        sup.apply(config(["b": CheckConfig(command: "b")]), projectId: pid, directory: dir)
        #expect(sup.results(for: pid).map(\.name) == ["b"])
        #expect(sup.result(projectId: pid, name: "a") == nil)

        sup.removeWorkspace(pid)
        #expect(sup.results(for: pid).isEmpty)
    }

    /// Results come back name sorted, so the popover keeps a stable order.
    @Test func resultsAreSortedByName() async {
        let launcher = FakeProcessLauncher()
        for command in ["a", "b", "c"] { launcher.immediateExit[command] = 0 }
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["npm": CheckConfig(command: "a"), "composer": CheckConfig(command: "b"),
                          "migrations": CheckConfig(command: "c")]),
                  projectId: pid, directory: dir)
        #expect(sup.results(for: pid).isEmpty)
        for name in ["npm", "migrations", "composer"] { _ = await sup.runAndWait(projectId: pid, name: name) }
        #expect(sup.results(for: pid).map(\.name) == ["composer", "migrations", "npm"])
    }

    /// The results are observable state: the control channel encodes them inside
    /// observation tracking, so a new result has to reach an observer.
    @Test func aNewResultReachesAnObserver() async {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 1
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["c": CheckConfig(command: "check")]), projectId: pid, directory: dir)
        let changed = Flag()
        withObservationTracking {
            _ = sup.result(projectId: pid, name: "c")
        } onChange: {
            changed.set()
        }
        _ = await sup.runAndWait(projectId: pid, name: "c")
        #expect(changed.value)
    }

    /// A check gets no `WIETTY_*` variables, as the scheduled path never gave it any:
    /// a reference expands to empty in the shell, and the run is never refused as
    /// blocked for an unset variable.
    @Test func aCheckNamingAWiettyVariableLaunchesWithoutBeingBlocked() {
        let launcher = FakeProcessLauncher()
        let sup = CheckSupervisor(launcher: launcher)
        sup.apply(config(["pr": CheckConfig(command: "test -n \"$WIETTY_PR_NUMBER\"")]),
                  projectId: pid, directory: dir)
        #expect(sup.run(projectId: pid, name: "pr"))
        #expect(launcher.launches.count == 1)
        #expect(launcher.last.environment.keys.contains { $0.hasPrefix("WIETTY_") } == false)
        #expect(sup.check(projectId: pid, name: "pr")?.state == .running)
    }

    private final class Flag: @unchecked Sendable {
        private(set) var value = false
        func set() { value = true }
    }
}
