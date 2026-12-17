import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The core built and started by itself (`CoreRuntime`): the stack, the store and the
/// servers, the launch's order, and the teardown.
///
/// Many cores run in the test process, so every runtime here is made with overrides
/// for all that could meet another: both sockets on paths of the test's own, the remote
/// server and the MCP host on 127.0.0.1 and ports the system chooses, a defaults suite,
/// a config and a profile file of its own.
@Suite(.serialized) @MainActor struct CoreRuntimeTests {
    private let suites = DefaultsSuites()

    /// A monitor that counts its starts, runs `onStart` at each, and keeps the handler
    /// it was handed.
    private final class RecordingMonitor: SessionMonitoring, @unchecked Sendable {
        var starts = 0
        var onStart: (@MainActor () -> Void)?
        var handler: (@MainActor (MonitorEvent) -> Void)?

        func start(onEvent: @escaping @MainActor (MonitorEvent) -> Void) {
            MainActor.assumeIsolated {
                starts += 1
                onStart?()
            }
            handler = onEvent
        }

        func stop() { handler = nil }
    }

    /// Where a test's runtime keeps its files: a directory of its own in the sandbox.
    private struct Place {
        let directory: URL
        let config: WiettyConfigFile
        let profileFile: TerminalProfileFile

        init() throws {
            directory = TestScratch.root.appendingPathComponent("cr-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            config = WiettyConfigFile(url: directory.appendingPathComponent("config"))
            profileFile = TerminalProfileFile(url: directory.appendingPathComponent("terminal-profile.json"))
        }
    }

    private func overrides(_ place: Place, endpoints: LocalEndpoints = testCoreEndpoints(),
                           defaults: UserDefaults? = nil) -> CoreRuntime.Overrides {
        var overrides = CoreRuntime.Overrides()
        overrides.endpoints = endpoints
        overrides.remoteHost = "127.0.0.1"
        overrides.remotePort = 0
        overrides.mcpPort = 0
        overrides.defaults = defaults ?? suites.make()
        overrides.config = place.config
        overrides.profileFile = place.profileFile
        return overrides
    }

    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    /// The runtime's teardown, then what the launch never stops (the MCP host), so no
    /// test leaves a server running.
    private func finish(_ runtime: CoreRuntime) async {
        runtime.stop()
        await runtime.servers?.stop()
    }

    /// A workspace folder in the place.
    private func workspaceFolder(in place: Place) throws -> URL {
        let folder = place.directory.appendingPathComponent("ws-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// `controlIsUp` is true from a start that bound the control socket until the stop.
    @Test func theControlSocketIsUpFromTheStartToTheStop() async throws {
        let place = try Place()
        let runtime = try CoreRuntime(overrides: overrides(place))
        defer { runtime.stop() }
        #expect(!runtime.controlIsUp)
        await runtime.start()
        #expect(runtime.controlIsUp)
        runtime.stop()
        #expect(!runtime.controlIsUp)
        await finish(runtime)
    }

    /// A control path under a regular file cannot be bound: the start carries on, and
    /// `controlIsUp` says nobody can reach the core.
    @Test func aControlSocketThatCannotBeBoundIsNotUp() async throws {
        let place = try Place()
        // In the temporary directory, not the sandbox: `sun_path` holds 104 bytes.
        let file = NSTemporaryDirectory() + "crf-\(UUID().uuidString.prefix(8))"
        try Data().write(to: URL(fileURLWithPath: file))
        defer { unlink(file) }
        let endpoints = LocalEndpoints(control: file + "/c.sock", stream: testCoreEndpoints().stream)
        let runtime = try CoreRuntime(overrides: overrides(place, endpoints: endpoints))
        defer { runtime.stop() }
        await runtime.start()
        #expect(!runtime.controlIsUp)
        #expect(runtime.servers != nil)
        await finish(runtime)
    }

    @Test func theLaunchRunsInOrder() async throws {
        let place = try Place()
        let monitor = RecordingMonitor()
        var overrides = overrides(place)
        overrides.monitor = monitor
        let runtime = try CoreRuntime(overrides: overrides)
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        var controlUp = false
        await runtime.start { controlUp = FileManager.default.fileExists(atPath: runtime.endpoints.control) }
        #expect(monitor.starts == 1)
        #expect(monitor.handler != nil)
        #expect(controlUp)
        #expect(runtime.servers != nil)
        #expect(runtime.setupError == nil)
        await finish(runtime)
    }

    /// The config holds a row whose session id names a terminal of an earlier launch.
    /// By the time the monitor is started it is cleared, so no event can arrive for it.
    @Test func theMonitorStartsAfterTheDeadSessionsAreCleared() async throws {
        let place = try Place()
        let defaults = suites.make()
        // An earlier launch's store on the same config: it opens a row on a fake
        // service and saves the row's session id.
        let dead = GhosttyService.sessionPrefix + "dead"
        let earlier = FakeTerminalService()
        earlier.handles = [TerminalHandle(sessionId: dead, windowId: "w")]
        let before = ProjectStore(defaults: defaults, config: place.config, service: earlier,
                                  gitProvider: FakeGitInfoProvider())
        let project = try before.addProject(url: try workspaceFolder(in: place))
        await before.openTerminal(for: project)
        #expect(before.projects.flatMap(\.terminals).map(\.sessionId) == [dead])

        let monitor = RecordingMonitor()
        var overrides = overrides(place, defaults: defaults)
        overrides.monitor = monitor
        let runtime = try CoreRuntime(overrides: overrides)
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        #expect(runtime.store.projects.flatMap(\.terminals).map(\.sessionId) == [dead])
        var sessionsAtStart: [String]?
        monitor.onStart = { sessionsAtStart = runtime.store.projects.flatMap(\.terminals).map(\.sessionId) }

        await runtime.start()

        #expect(monitor.starts == 1)
        #expect(sessionsAtStart == [""])
        // The handler is the store's: an event for the wiped id finds no row, and one
        // for a live row reaches the store.
        let handler = try #require(monitor.handler)
        handler(.bell(sessionId: dead))
        #expect(runtime.store.attention.isEmpty)
        let workspace = try #require(runtime.store.projects.first)
        await runtime.store.openTerminal(for: workspace)
        let live = try #require(runtime.store.projects.first?.terminals.first { !$0.sessionId.isEmpty })
        #expect(live.sessionId.hasPrefix(GhosttyService.sessionPrefix))
        handler(.bell(sessionId: live.sessionId))
        #expect(runtime.store.attention == [live.id])
        await finish(runtime)
    }

    @Test func aSecondStartMakesNothingNew() async throws {
        let place = try Place()
        let runtime = try CoreRuntime(overrides: overrides(place))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        var calls = 0
        await runtime.start { calls += 1 }
        let servers = try #require(runtime.servers)
        let host = servers.mcpHost
        let control = servers.localControlServer

        await runtime.start { calls += 1 }

        #expect(calls == 2)
        #expect(runtime.servers === servers)
        #expect(servers.mcpHost === host)
        #expect(servers.localControlServer === control)
        await finish(runtime)
    }

    @Test func stopClosesTheTerminalsAndUnlinksBothSockets() async throws {
        let place = try Place()
        let runtime = try CoreRuntime(overrides: overrides(place))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        await runtime.start()
        #expect(isSocket(runtime.endpoints.control))
        #expect(isSocket(runtime.endpoints.stream))
        let project = try runtime.store.addProject(url: try workspaceFolder(in: place))
        try await runtime.store.openSessionThrowing(for: project, kind: .terminal, show: false)
        let service = try #require(runtime.stack.ghosttyService)
        #expect(service.liveSessions.count == 1)

        runtime.stop()

        #expect(!FileManager.default.fileExists(atPath: runtime.endpoints.control))
        #expect(!FileManager.default.fileExists(atPath: runtime.endpoints.stream))
        #expect(service.liveSessions.isEmpty)
        await runtime.servers?.stop()
    }

    /// A terminal's model that says when it is let go, which closing its terminal does
    /// (`GhosttyService.closeAll` drops the registry's one reference).
    private final class WatchedModel: TerminalScreenModel, @unchecked Sendable {
        private let inner: GhosttyVtScreenModel
        private let onRelease: @Sendable () -> Void

        init(_ inner: GhosttyVtScreenModel, onRelease: @escaping @Sendable () -> Void) {
            self.inner = inner
            self.onRelease = onRelease
        }

        deinit { onRelease() }

        func write(_ bytes: [UInt8]) { inner.write(bytes) }
        func resize(to size: TerminalSize) { inner.resize(to: size) }
        func paintFrame() -> [UInt8] { inner.paintFrame() }
        func repaintFrame() -> (size: TerminalSize, frame: [UInt8])? { inner.repaintFrame() }
        func snapshotFrame() -> TerminalSnapshotFrame { inner.snapshotFrame() }
        var isAlternateScreen: Bool { inner.isAlternateScreen }
        func snapshot() -> Data { inner.snapshot() }
        func text(maxLines: Int) -> String { inner.text(maxLines: maxLines) }
        var size: TerminalSize { inner.size }
        func apply(_ profile: TerminalProfile) { inner.apply(profile) }
    }

    /// For each model let go, whether the control socket was still there.
    private final class Releases: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Bool] = []
        var controlSocketThere: [Bool] { lock.withLock { seen } }
        func record(_ there: Bool) { lock.withLock { seen.append(there) } }
    }

    /// `stop` stops the control channel before it closes the terminals, so no client
    /// asks anything of a terminal that is being closed. Seen from the terminal: when
    /// its model is let go, inside `stop`, the control socket is gone already. The
    /// terminal runs a program that writes nothing, so no read of the stream holds its
    /// model at that moment.
    @Test func stopEndsTheControlChannelBeforeItClosesTheTerminals() async throws {
        let place = try Place()
        var overrides = overrides(place)
        let control = try #require(overrides.endpoints).control
        let releases = Releases()
        overrides.makeScreenModel = { size, lines, profile, effects in
            WatchedModel(try GhosttyVtScreenModel(size: size, scrollbackLines: lines, profile: profile,
                                                  effects: effects)) {
                var info = stat()
                releases.record(lstat(control, &info) == 0)
            }
        }
        let runtime = try CoreRuntime(overrides: overrides)
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        await runtime.start()
        #expect(isSocket(control))
        let folder = try workspaceFolder(in: place)
        _ = try await runtime.stack.service.open(folder: folder, existingWindowId: nil, command: "/bin/sleep 600")
        #expect(releases.controlSocketThere.isEmpty)

        runtime.stop()

        // Let go inside `stop`, after the control socket was unlinked.
        #expect(releases.controlSocketThere == [false])
        await runtime.servers?.stop()
    }

    /// A stream socket that cannot be bound is the stack's startup error, which every
    /// open fails with. The control channel does not depend on it and is served.
    @Test func aStreamSocketThatCannotBeBoundRefusesEveryOpenAndStillServesControl() async throws {
        let place = try Place()
        // A regular file where the socket's directory should be.
        let blocker = NSTemporaryDirectory() + "cr-\(UUID().uuidString.prefix(8))-f"
        try #require(FileManager.default.createFile(atPath: blocker, contents: Data()))
        defer { unlink(blocker) }
        let paths = testCoreEndpoints()
        let endpoints = LocalEndpoints(control: paths.control, stream: blocker + "/s.sock")
        let runtime = try CoreRuntime(overrides: overrides(place, endpoints: endpoints))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        let reason = try #require(runtime.setupError)
        #expect(runtime.stack.ghosttyService == nil)

        let project = try runtime.store.addProject(url: try workspaceFolder(in: place))
        await #expect(throws: StoreError.terminal(reason)) {
            try await runtime.store.openSessionThrowing(for: project, kind: .terminal, show: false)
        }

        await runtime.start()
        #expect(isSocket(endpoints.control))
        await finish(runtime)
        #expect(!FileManager.default.fileExists(atPath: endpoints.control))
    }

    /// A control path that is empty (one `LocalSocketPaths` could not name) binds
    /// nothing, here or anywhere, and a client finds the section unreachable.
    @Test func anEmptyControlPathIsAnUnreachableSection() async throws {
        let place = try Place()
        let endpoints = LocalEndpoints(control: "", stream: testCoreEndpoints().stream)
        let runtime = try CoreRuntime(overrides: overrides(place, endpoints: endpoints))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        let here = FileManager.default.currentDirectoryPath
        let before = try FileManager.default.contentsOfDirectory(atPath: here)
        var calls = 0
        await runtime.start { calls += 1 }

        #expect(calls == 1)
        #expect(runtime.servers?.localControlServer == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: here) == before)
        let client = WorkspaceStore.local(path: { runtime.endpoints.control },
                                          requestTimeout: .seconds(10), retryDelay: .seconds(3600))
        defer { client.stop() }
        client.start()
        await controlUntil("the client giving up on the link") { client.state == .unreachable }
        await finish(runtime)
    }

    @Test func theSavedProfileIsTheStacksProfileAtTheStart() throws {
        let place = try Place()
        let unusual = TerminalProfileSettingsTests.unusual
        try place.profileFile.write(unusual.settings)
        let runtime = try CoreRuntime(overrides: overrides(place))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        #expect(runtime.stack.profile == unusual)
    }

    @Test func aProfileRequestReachesTheStackAndTheFile() async throws {
        let place = try Place()
        let runtime = try CoreRuntime(overrides: overrides(place))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        await runtime.start()
        let servers = try #require(runtime.servers)
        let profile = TerminalProfileSettingsTests.unusual

        let answer = await servers.controlDispatcher.handle(
            method: ControlMethod.terminalSetProfile, params: try ControlJSON.encode(profile.settings), local: true)

        #expect(try answer.get() == ControlJSON.emptyObject)
        #expect(runtime.stack.profile == profile)
        #expect(place.profileFile.read() == profile)
        await finish(runtime)
    }

    @Test func theSettingsPartNamesThisBuildAndTheSetupError() async throws {
        let place = try Place()
        let runtime = try CoreRuntime(overrides: overrides(place))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        await runtime.start()
        let client = WorkspaceStore.local(path: { runtime.endpoints.control },
                                          requestTimeout: .seconds(10), retryDelay: .seconds(3600))
        defer { client.stop() }
        client.start()
        await controlUntil("the settings part") { client.settings != nil }
        let server = try #require(client.settings?.server)
        #expect(server.build == BuildIdentity.current)
        #expect(server.setupError == runtime.setupError)
        await finish(runtime)
    }

    @Test func onServerStopReachesTheDispatcher() async throws {
        let place = try Place()
        let runtime = try CoreRuntime(overrides: overrides(place))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        var stops = 0
        runtime.onServerStop = { stops += 1 }
        await runtime.start()
        let servers = try #require(runtime.servers)
        servers.controlDispatcher.stopDelay = .zero

        let answer = await servers.controlDispatcher.handle(
            method: ControlMethod.serverStop, params: ControlJSON.emptyObject, local: true)
        #expect(try answer.get() == ControlJSON.emptyObject)
        await controlUntil("the stop handler") { stops == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(stops == 1)
        await finish(runtime)
    }

    /// Whether a client connects to the Unix socket at `path`.
    private func connects(to path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }

    /// A socket file nobody listens on, as a core that died leaves one: bound, then
    /// closed without an unlink.
    private func leaveStaleSocket(at path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
    }

    /// A second core on the same lock is refused before it binds anything: neither of
    /// its socket paths exists afterwards, and the first core's are untouched.
    @Test func theLockIsTakenBeforeAnythingIsBound() throws {
        let place = try Place()
        let lock = place.directory.appendingPathComponent(ServerLock.fileName)
        var first = overrides(place)
        first.lock = lock
        let runtime = try CoreRuntime(overrides: first)
        defer { runtime.stop() }
        let other = testCoreEndpoints()
        var second = overrides(place, endpoints: other)
        second.lock = lock

        #expect(throws: ServerLockError.held) { _ = try CoreRuntime(overrides: second) }

        #expect(!FileManager.default.fileExists(atPath: other.control))
        #expect(!FileManager.default.fileExists(atPath: other.stream))
        #expect(isSocket(runtime.endpoints.stream))
    }

    /// The lock is the core's for its life: once it is stopped and let go, another
    /// core takes the same lock.
    @Test func aCoreThatEndsFreesTheLock() throws {
        let place = try Place()
        let lock = place.directory.appendingPathComponent(ServerLock.fileName)
        var first = overrides(place)
        first.lock = lock
        var runtime: CoreRuntime? = try CoreRuntime(overrides: first)
        runtime?.stop()
        runtime = nil
        var second = overrides(place)
        second.lock = lock

        let next = try CoreRuntime(overrides: second)
        next.stop()
    }

    /// Sockets of a test's own are shared with nobody, so with no lock given none is
    /// taken: two such cores are both made.
    @Test func endpointsOfTheTestsOwnTakeNoLock() throws {
        let place = try Place()
        let one = try CoreRuntime(overrides: overrides(place))
        defer { one.stop() }
        let two = try CoreRuntime(overrides: overrides(place))
        defer { two.stop() }
        #expect(one.endpoints != two.endpoints)
    }

    /// The launch's core listens on the settings directory's fixed names and locks its
    /// `server.lock`. Not by making a default core here: that would take the test
    /// host's sandbox and its sockets.
    @Test func theDefaultEndpointsAreTheFixedNamesOfTheSettingsDirectory() {
        let url = TestScratch.root.appendingPathComponent("settings-\(UUID().uuidString.prefix(8))",
                                                          isDirectory: true)
        #expect(CoreRuntime.defaultEndpoints(in: url) == LocalSocketPaths.fixed(in: url))
        #expect(CoreRuntime.defaultLock(in: url) == url.appendingPathComponent("server.lock"))
    }

    /// A core that died leaves its socket files behind. The core that holds the lock
    /// is the directory's only server, and binding replaces both files: it starts and
    /// listens on both paths.
    @Test func aCoreStartsOverTheSocketsADeadOneLeft() async throws {
        let place = try Place()
        let endpoints = testCoreEndpoints()
        try leaveStaleSocket(at: endpoints.control)
        try leaveStaleSocket(at: endpoints.stream)
        defer {
            unlink(endpoints.control)
            unlink(endpoints.stream)
        }
        #expect(isSocket(endpoints.control) && !connects(to: endpoints.control))
        #expect(isSocket(endpoints.stream) && !connects(to: endpoints.stream))
        var given = overrides(place, endpoints: endpoints)
        given.lock = place.directory.appendingPathComponent(ServerLock.fileName)
        let runtime = try CoreRuntime(overrides: given)
        defer { runtime.stop() }
        #expect(runtime.setupError == nil)

        await runtime.start()

        #expect(connects(to: endpoints.control))
        #expect(connects(to: endpoints.stream))
        await finish(runtime)
    }

    @Test func theStoresScrollbackReachesTheService() throws {
        let place = try Place()
        let runtime = try CoreRuntime(overrides: overrides(place))
        // Also when a check below fails; a second stop does nothing.
        defer { runtime.stop() }
        runtime.store.scrollbackLines = 4321
        #expect(runtime.stack.ghosttyService?.scrollbackLines() == 4321)
    }

    // MARK: - A stop ends the managed processes

    /// A runtime whose supervisors launch for real, with one workspace in the place
    /// whose one process runs the shell script `script`, which writes its pid to the
    /// returned file and then becomes a `sleep 300`.
    private func runtimeWithSleeper(_ place: Place, script: String) throws -> (CoreRuntime, ManagedProcess, URL) {
        var spawning = overrides(place)
        spawning.launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        let runtime = try CoreRuntime(overrides: spawning)
        let folder = try workspaceFolder(in: place)
        let pidFile = folder.appendingPathComponent("pid")
        let scriptFile = folder.appendingPathComponent("sleeper.sh")
        try Data((script.replacingOccurrences(of: "PIDFILE", with: "'\(pidFile.path)'") + "\n").utf8)
            .write(to: scriptFile)
        let project = try runtime.store.addProject(url: folder)
        let config = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                     processes: ["sleeper": ProcessConfig(command: "/bin/sh '\(scriptFile.path)'",
                                                                          kind: .longRunning, autoRestart: true)],
                                     tests: [:], checks: [:])
        runtime.store.processes.apply(config, projectId: project.id, directory: project.url)
        let process = try #require(runtime.store.processes.process(projectId: project.id, name: "sleeper"))
        return (runtime, process, pidFile)
    }

    /// The pid the script wrote, once it is there (at most five seconds).
    private func writtenPid(_ file: URL) async throws -> pid_t {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            try #require(ContinuousClock.now < deadline, "the sleeper never wrote its pid")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Whether `pid` is gone within `limit`, polled.
    private func gone(_ pid: pid_t, within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while kill(pid, 0) == 0 || errno != ESRCH {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Runs the sleeper of `script`, stops the runtime and says how long the stop took
    /// and whether the sleeper and its group were gone soon after. A sleeper still
    /// there at the end is killed, so no run leaves one behind.
    private func stopEnds(script: String) async throws -> (took: Duration, pidGone: Bool, groupGone: Bool) {
        let place = try Place()
        let (runtime, process, pidFile) = try runtimeWithSleeper(place, script: script)
        // Also when a step below throws: a stop ends every group, and a second does nothing.
        defer { runtime.stop() }
        #expect(process.start())
        let pid = try await writtenPid(pidFile)
        let group = getpgid(pid)
        defer {
            // Through the process first: a sleeper killed behind its back would be
            // restarted (`auto_restart`).
            process.kill()
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            if group > 0, killpg(group, 0) == 0 { killpg(group, SIGKILL) }
        }
        #expect(group > 0)
        let started = ContinuousClock.now
        runtime.stop()
        let took = ContinuousClock.now - started
        let pidGone = await gone(pid, within: .milliseconds(500))
        let groupGone = await gone(-group, within: .milliseconds(500))
        // The exit the launcher reports after the stop restarts nothing: the process
        // settles, with no new launch.
        try await Task.sleep(for: .milliseconds(200))
        #expect(process.state == ProcessState.idle)
        return (took, pidGone, groupGone)
    }

    /// `stop` ends a running managed process and its process group: a `sleep 300` that
    /// takes SIGTERM is gone at once, and the process restarts nothing though it has
    /// `auto_restart`.
    @Test func aStopEndsARunningProcess() async throws {
        let bound = CoreRuntime.jobShutdownBound
        let result = try await stopEnds(script: "echo $$ > PIDFILE\nexec /bin/sleep 300")
        #expect(result.pidGone)
        #expect(result.groupGone)
        #expect(result.took < bound + .milliseconds(500), "the stop took \(result.took)")
    }

    /// A process that ignores SIGTERM is killed once the bound is spent, and `stop`
    /// returns within about the bound.
    @Test func aStopKillsAProcessThatIgnoresTermination() async throws {
        let bound = CoreRuntime.jobShutdownBound
        let result = try await stopEnds(script: "trap '' TERM\necho $$ > PIDFILE\nexec /bin/sleep 300")
        #expect(result.pidGone)
        #expect(result.groupGone)
        #expect(result.took < bound + .milliseconds(500), "the stop took \(result.took)")
    }
}

/// The window's callback in the core's launch, with a client on the real socket. Not on
/// the main actor, as `CoreRuntimeTests` is: the client's reads block, and the session
/// answers there. Moved from `ServerRuntimeTests`, which no longer holds a core.
@Suite struct CoreRuntimeControlTests {
    /// Box for what the callback saw, read after `start` returned.
    private final class Seen: @unchecked Sendable {
        var calls = 0
        var mcpStatus: MCPServerStatus?
        var client: ControlSocketClient?
        var connectError: (any Error)?
    }

    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    /// `whenControlIsUp` is called once the core's control socket listens and before
    /// the MCP host has started: inside it the status is still `stopped` and a client
    /// connects to the socket. That client is then served. A second start makes
    /// nothing new and calls the callback again.
    @Test func whenControlIsUpComesAfterTheSocketAndBeforeTheMCPHost() async throws {
        let pair = try await MainActor.run { try TestCore() }
        let store = await pair.core.store
        let path = await pair.core.endpoints.control
        let seen = Seen()
        await pair.core.start(whenControlIsUp: {
            seen.calls += 1
            seen.mcpStatus = store.mcpStatus
            // A connect only: the session answers on this actor, so no reply is
            // waited for here.
            do { seen.client = try ControlSocketClient(path: path) } catch { seen.connectError = error }
        })
        #expect(seen.calls == 1)
        #expect(seen.mcpStatus == .stopped)
        #expect(seen.connectError == nil)
        // Not `#require`: the servers are stopped on every way out (a `defer` cannot
        // await).
        guard let client = seen.client else {
            Issue.record("no client connected")
            await pair.end()
            return
        }
        client.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(client.next() == .hello(protocolVersion: ControlProtocol.version))
        guard case .state(ControlPart.workspaces, _) = client.nextWorkspaces() else {
            Issue.record("no workspaces part came")
            await pair.end()
            return
        }
        // The MCP host was started after the callback.
        await controlUntil("the MCP host running") {
            if case .running = store.mcpStatus { true } else { false }
        }
        client.close()

        guard let servers = await pair.core.servers else {
            Issue.record("no servers")
            await pair.end()
            return
        }
        await pair.core.start(whenControlIsUp: { seen.calls += 1 })
        #expect(seen.calls == 2)
        #expect(await pair.core.servers === servers)
        #expect(await servers.localControlServer?.isRunning == true)

        await pair.end()
        #expect(!isSocket(path))
    }
}
