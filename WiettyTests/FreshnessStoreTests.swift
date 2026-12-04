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

    /// A store with one workspace holding one check, and its folder.
    private func storeWithCheck(_ launcher: FakeProcessLauncher, _ check: CheckConfig,
                                name: String = "c") throws -> (ProjectStore, UUID, URL) {
        let store = store(launcher)
        let folder = makeTempFolder(named: "proj")
        try store.addProject(url: folder)
        let id = store.projects[0].id
        store.addCheck(name: name, config: check, for: id)
        return (store, id, folder)
    }

    @Test func aScheduledPassRunsACheckOnceAndReusesThePassOnTheNextTick() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, id, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)

        await store.refreshAllGitInfo()
        #expect(launcher.launches.count == 1)
        #expect(store.freshness(for: id).map(\.actionNeeded) == [false])

        await store.refreshAllGitInfo()
        #expect(launcher.launches.count == 1)
        #expect(store.freshness(for: id).map(\.actionNeeded) == [false])
    }

    @Test func aChangedWatchFileRunsTheCheckAgain() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, _, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        let lock = folder.appendingPathComponent("composer.lock")
        try "one".write(to: lock, atomically: true, encoding: .utf8)

        await store.refreshAllGitInfo()
        try "two".write(to: lock, atomically: true, encoding: .utf8)
        await store.refreshAllGitInfo()
        #expect(launcher.launches.count == 2)
    }

    /// A failing check is never remembered, so it runs on every tick until it passes.
    @Test func aFailingCheckRunsOnEveryTick() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 1
        let (store, id, folder) = try storeWithCheck(
            launcher, CheckConfig(command: "check", message: "run composer install", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)

        await store.refreshAllGitInfo()
        await store.refreshAllGitInfo()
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

        await store.refreshAllGitInfo()
        #expect(launcher.launches.count == 1)
        #expect(store.runCheckNow(projectId: id, name: "c"))
        #expect(launcher.launches.count == 2)
        await store.refreshAllGitInfo()
        #expect(launcher.launches.count == 3)
        await store.refreshAllGitInfo()
        #expect(launcher.launches.count == 3)
        #expect(store.runCheckNow(projectId: id, name: "ghost") == false)
    }

    /// A Run now that fails is not papered over by a pass remembered before it.
    @Test func aFailingRunNowIsNotHiddenByARememberedPass() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 0
        let (store, id, folder) = try storeWithCheck(launcher, CheckConfig(command: "check", watch: "composer.lock"))
        try "one".write(to: folder.appendingPathComponent("composer.lock"), atomically: true, encoding: .utf8)
        await store.refreshAllGitInfo()

        launcher.immediateExit["check"] = 1
        store.runCheckNow(projectId: id, name: "c")
        // The run ended at launch; the pass after it runs the check again rather than
        // reusing the old pass, and records the failure.
        await store.refreshAllGitInfo()
        #expect(launcher.launches.count == 3)
        #expect(store.freshness(for: id).needsAttention)
    }

    /// A scheduled pass skips a check that Run now has in flight, rather than waiting
    /// on it or starting it twice.
    @Test func aScheduledPassSkipsACheckRunNowHasInFlight() async throws {
        let launcher = FakeProcessLauncher()
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "check"))
        #expect(store.runCheckNow(projectId: id, name: "c"))

        await store.refreshAllGitInfo()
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

        await store.refreshAllGitInfo()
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
        store.setShellInit(["export PATH=/opt/bin:$PATH"], for: id)
        launcher.immediateExit["export PATH=/opt/bin:$PATH\ncheck"] = 0

        await store.refreshAllGitInfo()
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

        await store.refreshAllGitInfo()

        #expect(launcher.launches.isEmpty)
        #expect(store.freshness(for: id).isEmpty)
    }

    @Test func removingProjectClearsFreshness() async throws {
        let launcher = FakeProcessLauncher()
        launcher.immediateExit["check"] = 1
        let (store, id, _) = try storeWithCheck(launcher, CheckConfig(command: "check"))
        await store.refreshAllGitInfo()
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
        await store.refreshAllGitInfo()
        #expect(store.freshness(for: id).isEmpty == false)

        store.removeCheck(name: "c", for: id)
        #expect(store.freshness(for: id).contains { $0.name == "c" } == false)
        #expect(store.projects[0].configChecks == nil)
    }

    /// The mutators mirror the test mutators: add, rename-via-update, and refuse a
    /// duplicate name.
    @Test func checkMutatorsAddUpdateAndRefuseDuplicates() throws {
        let store = store(FakeProcessLauncher())
        try store.addProject(url: makeTempFolder(named: "proj"))
        let id = store.projects[0].id

        #expect(store.addCheck(name: "composer", config: CheckConfig(command: "a"), for: id) == true)
        #expect(store.addCheck(name: "composer", config: CheckConfig(command: "b"), for: id) == false)
        #expect(store.updateCheck(originalName: "composer", name: "npm",
                                  config: CheckConfig(command: "c"), for: id) == true)
        #expect(store.projects[0].configChecks?["npm"]?.command == "c")
        #expect(store.projects[0].configChecks?["composer"] == nil)
    }
}
