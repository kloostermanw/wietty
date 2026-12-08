import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The store's scheduled freshness pass: the cache rule decides, `CheckSupervisor`
/// runs, and the results the marker reads are the supervisor's.
@Suite @MainActor struct FreshnessStoreTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test.\(UUID().uuidString)")!
    }

    private func makeTempFolder(named name: String) -> URL {
        let base = TestScratch.root.appendingPathComponent(UUID().uuidString)
        let url = base.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func store(_ launcher: FakeProcessLauncher) -> ProjectStore {
        ProjectStore(defaults: makeDefaults(), service: FakeTerminalService(),
                     gitProvider: FakeGitInfoProvider(),
                     processSupervisor: ProcessSupervisor(launcher: FakeProcessLauncher()),
                     testSupervisor: TestSupervisor(launcher: FakeProcessLauncher()),
                     checkSupervisor: CheckSupervisor(launcher: launcher))
    }

    /// A refresh of every check, then the end of each workspace's pass of checks,
    /// which runs in a task of its own.
    private func refresh(_ store: ProjectStore) async {
        await store.refreshAllGitInfo()
        for project in store.projects { await store.freshnessPass(for: project.id)?.value }
    }

    /// Lets the main actor run the tasks queued on it until the launcher has seen
    /// `count` launches, a bounded number of turns, for a pass whose check is left
    /// running and so has no end to await.
    private func untilLaunched(_ launcher: FakeProcessLauncher, _ count: Int) async {
        for _ in 0..<1000 where launcher.launches.count < count { await Task.yield() }
    }

    /// A store with one workspace holding one check, and its folder.
    private func storeWithCheck(_ launcher: FakeProcessLauncher, _ check: CheckConfig,
                                name: String = "c") throws -> (ProjectStore, UUID, URL) {
        let store = store(launcher)
        let folder = makeTempFolder(named: "proj")
        try store.addProject(url: folder)
        let id = store.projects[0].id
        store.syncForTest(id)
        try store.addCheck(name: name, config: check, for: id)
        return (store, id, folder)
    }

    @Test func aScheduledPassRunsACheckOnceAndReusesThePassOnTheNextTick() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, id, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)

        await refresh(store)
        #expect(launcher.launches.count == 1)
        #expect(store.freshness(for: id).map(\.actionNeeded) == [false])

        await refresh(store)
        #expect(launcher.launches.count == 1)
        #expect(store.freshness(for: id).map(\.actionNeeded) == [false])
    }

    @Test func aChangedWatchFileRunsTheCheckAgain() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, _, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        let lock = folder.appendingPathComponent("composer.lock")
        try "one".write(to: lock, atomically: true, encoding: .utf8)

        await refresh(store)
        try "two".write(to: lock, atomically: true, encoding: .utf8)
        await refresh(store)
        #expect(launcher.launches.count == 2)
    }

    /// A failing check is never remembered, so it runs on every tick until it passes.
    @Test func aFailingCheckRunsOnEveryTick() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 1
        let (store, id, folder) = try storeWithCheck(
            launcher, CheckConfig(command: "check", message: "run composer install", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)

        await refresh(store)
        await refresh(store)
        #expect(launcher.launches.count == 2)
        #expect(store.freshness(for: id).needsAttention)
        #expect(store.freshness(for: id).first?.message == "run composer install")
    }

    /// Run now goes past a remembered pass, and forgets it, so the next tick runs the
    /// check once more and remembers that pass again.
    @Test func runCheckNowRunsPastACacheHitAndTheNextTickRunsOnceMore() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, id, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)

        await refresh(store)
        #expect(launcher.launches.count == 1)
        #expect(store.runCheckNow(projectId: id, name: "c"))
        #expect(launcher.launches.count == 2)
        await refresh(store)
        #expect(launcher.launches.count == 3)
        await refresh(store)
        #expect(launcher.launches.count == 3)
        #expect(store.runCheckNow(projectId: id, name: "ghost") == false)
    }

    /// A Run now that fails is not papered over by a pass remembered before it.
    @Test func aFailingRunNowIsNotHiddenByARememberedPass() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, id, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)
        await refresh(store)

        launcher.immediateExit["check"] = 1
        store.runCheckNow(projectId: id, name: "c")
        // The run ended at launch; the pass after it runs the check again rather than
        // reusing the old pass, and records the failure.
        await refresh(store)
        #expect(launcher.launches.count == 3)
        #expect(store.freshness(for: id).needsAttention)
    }

    /// A scheduled pass skips a check that Run now has in flight, rather than waiting
    /// on it or starting it twice.
    @Test func aScheduledPassSkipsACheckRunNowHasInFlight() async throws {
        let launcher = FakeProcessLauncher()
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "check"))
        #expect(store.runCheckNow(projectId: id, name: "c"))

        await refresh(store)
        #expect(launcher.launches.count == 1)
        #expect(store.checkSupervisor.check(projectId: id, name: "c")?.state == .running)
    }

    /// There is no second store of results: the store's answer is the supervisor's,
    /// whoever started the run.
    @Test func freshnessFollowsTheSupervisor() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 1
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "check"))
        #expect(store.freshness(for: id).isEmpty)

        await refresh(store)
        #expect(store.freshness(for: id) == store.checkSupervisor.results(for: id))
        #expect(store.freshness(for: id).needsAttention)

        launcher.immediateExit["check"] = 0
        _ = await store.checkSupervisor.runAndWait(projectId: id, name: "c")
        #expect(store.freshness(for: id) == store.checkSupervisor.results(for: id))
        #expect(store.freshness(for: id).needsAttention == false)
    }

    /// The workspace's `shell_init` runs ahead of the check's command.
    @Test func aCheckRunsWithTheWorkspaceShellInit() async throws {
        let launcher = FakeProcessLauncher()
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "check"))
        try store.setShellInit(["export PATH=/opt/bin:$PATH"], for: id)
        launcher.immediateExit["export PATH=/opt/bin:$PATH\ncheck"] = 0

        await refresh(store)
        #expect(launcher.last.command == "export PATH=/opt/bin:$PATH\ncheck")
    }

    /// The store hands a check no `WIETTY_*` variables, on a Run now as on a tick, so a
    /// check naming one is run, with the reference expanding to empty, never blocked.
    @Test func aCheckGetsNoWiettyVariablesAndIsNeverBlockedForOne() throws {
        let launcher = FakeProcessLauncher()
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "echo $WIETTY_WORKSPACE_PATH $WIETTY_PR_NUMBER"))
        #expect(store.runCheckNow(projectId: id, name: "c"))
        #expect(launcher.launches.count == 1)
        #expect(launcher.last.environment.keys.contains { $0.hasPrefix("WIETTY_") } == false)
        #expect(store.checkSupervisor.check(projectId: id, name: "c")?.state == .running)
    }

    /// A workspace with no configured checks runs nothing and shows no marker.
    @Test func noConfiguredChecksMeansNoRunAndNoResults() async throws {
        let launcher = FakeProcessLauncher()
        let store = store(launcher)
        try store.addProject(url: makeTempFolder(named: "proj"))
        let id = store.projects[0].id

        await refresh(store)

        #expect(launcher.launches.isEmpty)
        #expect(store.freshness(for: id).isEmpty)
    }

    @Test func removingProjectClearsFreshness() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 1
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "check"))
        await refresh(store)
        #expect(store.freshness(for: id).isEmpty == false)

        store.remove(store.projects[0])
        #expect(store.freshness(for: id).isEmpty)
    }

    /// Removing a check drops its stored result so the marker stops asking for a
    /// check that no longer exists.
    @Test func removingCheckDropsItsResult() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 1
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "check"))
        await refresh(store)
        #expect(store.freshness(for: id).isEmpty == false)

        try store.removeCheck(name: "c", for: id)
        #expect(store.freshness(for: id).contains { $0.name == "c" } == false)
        #expect(store.projects[0].configChecks == nil)
    }

    // MARK: A check that does not end

    /// A scheduled pass of checks holds up nothing but its own workspace's checks: with
    /// one workspace's check left running, a refresh of everything else completes and
    /// another workspace's check runs.
    @Test func aHungCheckHoldsUpNothingButItsOwnWorkspacesChecks() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["other"] = 1
        let git = FakeGitInfoProvider()
        let store = ProjectStore(defaults: makeDefaults(), service: FakeTerminalService(), gitProvider: git,
                                 processSupervisor: ProcessSupervisor(launcher: FakeProcessLauncher()),
                                 testSupervisor: TestSupervisor(launcher: FakeProcessLauncher()),
                                 checkSupervisor: CheckSupervisor(launcher: launcher))
        for name in ["stuck", "other"] {
            let folder = makeTempFolder(named: name)
            git.results[folder.standardizedFileURL.path] = GitInfo(
                branch: "main", behind: 0, ahead: 0, hasUpstream: true,
                issueNumber: nil, prNumber: nil, issueURL: nil, prURL: nil)
            try store.addProject(url: folder)
        }
        let stuck = store.projects[0].id
        let other = store.projects[1].id
        store.syncForTest(stuck)
        store.syncForTest(other)
        try store.addCheck(name: "hangs", config: CheckConfig(command: "pager"), for: stuck)
        try store.addCheck(name: "fails", config: CheckConfig(command: "other"), for: other)

        // Returns although the stuck check never exits.
        await store.refreshAllGitInfo()
        #expect(store.gitInfo[stuck] != nil)
        #expect(store.gitInfo[other] != nil)
        await store.freshnessPass(for: other)?.value
        #expect(store.freshness(for: other).needsAttention)
        let hung = try #require(store.checkSupervisor.check(projectId: stuck, name: "hangs"))
        #expect(hung.state == .running)
        let pass = try #require(store.freshnessPass(for: stuck))

        // Leave nothing waiting behind the test.
        hung.stop()
        launcher.launches.first { $0.command == "pager" }?.onExit(130)
        await pass.value
    }

    /// A second due tick while a workspace's pass is in flight starts no second pass,
    /// and once the stuck check is stopped the next tick runs the pass again.
    @Test func aWorkspacesPassesNeverOverlapAndAStoppedCheckRunsOnTheNextTick() async throws {
        let launcher = FakeProcessLauncher()
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "pager"))

        await store.refreshAllGitInfo()
        let pass = try #require(store.freshnessPass(for: id))
        await untilLaunched(launcher, 1)
        #expect(launcher.launches.count == 1)

        // A second due tick: the pass in flight is still the one, and the turns the
        // main actor is given cannot get a second launch out of it.
        await store.refreshAllGitInfo()
        #expect(store.freshnessPass(for: id) == pass)
        await untilLaunched(launcher, 2)
        #expect(launcher.launches.count == 1)
        #expect(store.freshnessPass(for: id) == pass)

        let check = try #require(store.checkSupervisor.check(projectId: id, name: "c"))
        check.stop()
        launcher.last.onExit(130)
        await pass.value
        #expect(store.freshnessPass(for: id) == nil)
        #expect(store.freshness(for: id).isEmpty)

        await store.refreshAllGitInfo()
        await untilLaunched(launcher, 2)
        #expect(launcher.launches.count == 2)
        // Leave nothing waiting behind the test.
        store.checkSupervisor.check(projectId: id, name: "c")?.stop()
        launcher.last.onExit(130)
        await store.freshnessPass(for: id)?.value
    }

    /// Removing a workspace while its pass waits on a check ends the pass, and leaves
    /// nothing of the workspace behind.
    @Test func removingAWorkspaceEndsItsPass() async throws {
        let launcher = FakeProcessLauncher()
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "pager"))
        await store.refreshAllGitInfo()
        let pass = try #require(store.freshnessPass(for: id))
        await untilLaunched(launcher, 1)
        #expect(launcher.launches.count == 1)

        store.remove(store.projects[0])
        await pass.value
        #expect(store.freshnessPass(for: id) == nil)
        #expect(store.freshness(for: id).isEmpty)
    }

    // MARK: The cache and the results

    /// Remembered, but with no result to let stand (the check left the workspace and
    /// came back before a pass), the check runs rather than showing nothing.
    @Test func aRememberedPassWithNoResultRunsAnyway() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, id, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)
        await refresh(store)
        #expect(launcher.launches.count == 1)

        let config = CheckConfig(command: "check", watch: "composer.lock")
        try store.updateCheck(originalName: "c", name: "d", config: config, for: id)
        try store.updateCheck(originalName: "d", name: "c", config: config, for: id)
        #expect(store.freshness(for: id).isEmpty)

        await refresh(store)
        #expect(launcher.launches.count == 2)
        #expect(store.freshness(for: id).map(\.name) == ["c"])
    }

    /// A pass forgets what it remembered of a check that is no longer defined, so a
    /// check added back under that name later is run, not let stand on a pass of
    /// the check it replaced.
    @Test func aPassForgetsTheCacheOfAnUndefinedCheck() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, id, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)
        await refresh(store)

        let config = CheckConfig(command: "check", watch: "composer.lock")
        try store.updateCheck(originalName: "c", name: "d", config: config, for: id)
        await refresh(store)       // runs "d" and forgets "c"
        #expect(launcher.launches.count == 2)
        try store.updateCheck(originalName: "d", name: "c", config: config, for: id)
        // A failing result for the returned "c", from a run that went past the store.
        launcher.immediateExit["check"] = 1
        _ = await store.checkSupervisor.runAndWait(projectId: id, name: "c")
        #expect(launcher.launches.count == 3)

        launcher.immediateExit["check"] = 0
        await refresh(store)
        #expect(launcher.launches.count == 4)
        #expect(store.freshness(for: id).needsAttention == false)
    }

    /// The mutators mirror the test mutators: add, rename-via-update, and refuse a
    /// duplicate name.
    @Test func checkMutatorsAddUpdateAndRefuseDuplicates() throws {
        let store = store(FakeProcessLauncher())
        try store.addProject(url: makeTempFolder(named: "proj"))
        let id = store.projects[0].id
        store.syncForTest(id)

        try store.addCheck(name: "composer", config: CheckConfig(command: "a"), for: id)
        #expect(throws: ConfigEditError.nameTaken) {
            try store.addCheck(name: "composer", config: CheckConfig(command: "b"), for: id)
        }
        try store.updateCheck(originalName: "composer", name: "npm", config: CheckConfig(command: "c"), for: id)
        #expect(store.projects[0].configChecks?["npm"]?.command == "c")
        #expect(store.projects[0].configChecks?["composer"] == nil)
    }
}
