import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What is left of the runtime: composition, and the order the window depends on. The
/// servers themselves and how they follow the settings are `CoreServersTests`'.
@Suite struct ServerRuntimeTests {
    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    private let suites = DefaultsSuites()

    /// The test host is the app, and the app's `start` runs at its launch: its own
    /// control socket, named by this process's pid, answers a `hello`. The socket is
    /// the host's own and what it serves is the host's sandboxed store.
    @Test func theAppsOwnStartServesItsControlSocket() async throws {
        let path = try LocalSocketPaths.control()
        // The launch may still be under way when the first test runs.
        await controlUntil("the host's control socket") { isSocket(path) }
        let client = try ControlSocketClient(path: path)
        client.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(client.next() == .hello(protocolVersion: ControlProtocol.version))
        guard case .state(ControlPart.workspaces, _) = client.nextWorkspaces() else {
            Issue.record("no workspaces part came")
            return
        }
    }

    /// Box for what the window's callback saw, read after `start` returned.
    private final class Seen: @unchecked Sendable {
        var calls = 0
        var mcpStatus: MCPServerStatus?
        var sessions: [String]?
        var client: ControlSocketClient?
        var connectError: (any Error)?
    }

    /// A store with one workspace and one row whose session id names a terminal of an
    /// earlier launch (`gt:`, the prefix the dead session sweep clears).
    @MainActor
    private func storeWithADeadSession(_ service: FakeTerminalService) async throws -> ProjectStore {
        // The second is the one a later open gets.
        service.handles = [TerminalHandle(sessionId: GhosttyService.sessionPrefix + "dead", windowId: "w"),
                           TerminalHandle(sessionId: GhosttyService.sessionPrefix + "live", windowId: "w")]
        let store = ProjectStore(defaults: suites.make(), service: service, gitProvider: FakeGitInfoProvider())
        let folder = TestScratch.root.appendingPathComponent("srt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = try store.addProject(url: folder)
        await store.openTerminal(for: project)
        #expect(store.projects.flatMap(\.terminals).map(\.sessionId) == [GhosttyService.sessionPrefix + "dead"])
        return store
    }

    /// `start` runs the core's part of the launch first: inside `whenControlIsUp` the dead
    /// session is already cleared. It then calls `whenControlIsUp` once the socket
    /// listens and before the MCP host has started: inside the callback the status is
    /// still `stopped` and a client connects to the socket. That client is then served.
    @Test func whenControlIsUpComesAfterTheSocketAndBeforeTheMCPHost() async throws {
        let path = NSTemporaryDirectory() + "srt-\(UUID().uuidString.prefix(8)).sock"
        let seen = Seen()
        let service = await MainActor.run { FakeTerminalService() }
        let store = try await storeWithADeadSession(service)
        let (runtime, stack) = await MainActor.run {
            (ServerRuntime(store: store, controlPath: path, remoteHost: "127.0.0.1", remotePort: 0, mcpPort: 0),
             TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil))
        }
        await runtime.start(terminals: stack, whenControlIsUp: {
            seen.calls += 1
            seen.mcpStatus = store.mcpStatus
            seen.sessions = store.projects.flatMap(\.terminals).map(\.sessionId)
            // A connect only: the session answers on this actor, so no reply is
            // waited for here.
            do { seen.client = try ControlSocketClient(path: path) } catch { seen.connectError = error }
        })
        #expect(seen.calls == 1)
        #expect(seen.mcpStatus == .stopped)
        #expect(seen.sessions == [""])
        #expect(seen.connectError == nil)
        let client = try #require(seen.client)
        client.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(client.next() == .hello(protocolVersion: ControlProtocol.version))
        guard case .state(ControlPart.workspaces, _) = client.nextWorkspaces() else {
            Issue.record("no workspaces part came")
            return
        }
        // The MCP host was started after the callback.
        await controlUntil("the MCP host running") {
            if case .running = store.mcpStatus { true } else { false }
        }
        client.close()

        // A second start makes nothing new and calls the window's callback again.
        let servers = try #require(await runtime.servers)
        let host = await servers.mcpHost
        await runtime.start(terminals: stack, whenControlIsUp: { seen.calls += 1 })
        #expect(seen.calls == 2)
        #expect(await runtime.servers === servers)
        #expect(await servers.mcpHost === host)
        #expect(await servers.localControlServer?.isRunning == true)

        await servers.stop()
        #expect(!isSocket(path))
        await MainActor.run { stack.ghostty.shutDown() }
    }

    /// The window's profile reaches the terminals through the control channel: after
    /// `start`, a local `terminal.set_profile` changes the stack's profile and is saved.
    @Test @MainActor func aProfileSentOnTheLocalChannelReachesTheStackAndIsSaved() async throws {
        let path = NSTemporaryDirectory() + "srt-\(UUID().uuidString.prefix(8)).sock"
        let file = TerminalProfileFile(url: TestScratch.root
            .appendingPathComponent("srt-profile-\(UUID().uuidString)")
            .appendingPathComponent("terminal-profile.json"))
        let store = ProjectStore(defaults: suites.make(), service: FakeTerminalService(),
                                 gitProvider: FakeGitInfoProvider())
        let runtime = ServerRuntime(store: store, controlPath: path, remoteHost: "127.0.0.1",
                                    remotePort: 0, mcpPort: 0, profileFile: file)
        let stack = TerminalStack.testing()
        defer { stack.ghostty.shutDown() }
        await runtime.start(terminals: stack)
        let servers = try #require(runtime.servers)
        let profile = TerminalProfileSettingsTests.unusual

        let answer = await servers.controlDispatcher.handle(
            method: ControlMethod.terminalSetProfile, params: try ControlJSON.encode(profile.settings), local: true)

        #expect(try answer.get() == ControlJSON.emptyObject)
        #expect(stack.ghostty.profile == profile)
        #expect(file.read() == profile)
        await servers.stop()
    }

    /// A monitor that records what the store held at the moment it was started, and
    /// keeps the listener it was handed so the test can deliver an event through it.
    private final class RecordingMonitor: SessionMonitoring, @unchecked Sendable {
        let snapshot: @MainActor () -> [String]
        var starts = 0
        var sessionsAtStart: [String]?
        var listener: (@MainActor (MonitorEvent) -> Void)?

        init(snapshot: @escaping @MainActor () -> [String]) { self.snapshot = snapshot }

        func start(onEvent: @escaping @MainActor (MonitorEvent) -> Void) {
            MainActor.assumeIsolated {
                starts += 1
                sessionsAtStart = snapshot()
            }
            listener = onEvent
        }

        func stop() { listener = nil }
    }

    /// The core's steps of the launch, in order: the dead sessions are cleared before the
    /// monitor starts, so no event can arrive for an id about to be wiped, and the monitor
    /// is handed the store's `handle`. Swapping the two would leave the dead id in the
    /// snapshot the monitor took when it was started.
    @Test @MainActor func theDeadSessionsAreClearedBeforeTheMonitorStarts() async throws {
        let service = FakeTerminalService()
        let store = try await storeWithADeadSession(service)
        let runtime = ServerRuntime(store: store)
        let monitor = RecordingMonitor { store.projects.flatMap(\.terminals).map(\.sessionId) }

        runtime.startCore(monitor: monitor)

        #expect(monitor.starts == 1)
        #expect(monitor.sessionsAtStart == [""])
        let listener = try #require(monitor.listener)
        // An event for the wiped id finds no row.
        listener(.bell(sessionId: GhosttyService.sessionPrefix + "dead"))
        #expect(store.attention.isEmpty)
        // An event for a live row reaches the store.
        let project = try #require(store.projects.first)
        await store.openTerminal(for: project)
        let live = try #require(store.projects.first?.terminals.last)
        #expect(live.sessionId == GhosttyService.sessionPrefix + "live")
        listener(.bell(sessionId: live.sessionId))
        #expect(store.attention == [live.id])
    }
}
