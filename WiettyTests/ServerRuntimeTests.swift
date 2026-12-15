import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What is left of the runtime: the frontend's hold on the core (make, start, stop),
/// the window on another app's core when the settings directory's lock is held, and the
/// quit teardown. The core's launch and its order are `CoreRuntimeTests`', the servers
/// and how they follow the settings `CoreServersTests`'.
@Suite struct ServerRuntimeTests {
    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    /// The test host is the app, and the app's `start` runs at its launch: its own
    /// control socket, the sandbox's fixed name (or its fallback in the temporary
    /// directory, since the sandbox's path is long), answers a `hello`, and its core
    /// holds the sandbox's lock. The socket is the host's own and what it serves is the
    /// host's sandboxed store.
    @Test @MainActor func theAppsOwnStartServesItsControlSocket() async throws {
        let path = CoreRuntime.defaultEndpoints(in: SettingsDirectory.url).control
        try #require(!path.isEmpty)
        // The launch may still be under way when the first test runs.
        await controlUntil("the host's control socket") { isSocket(path) }
        #expect(throws: ServerLockError.held) {
            _ = try ServerLock(at: CoreRuntime.defaultLock(in: SettingsDirectory.url))
        }
        let client = try ControlSocketClient(path: path)
        // The reads block, and the host's session answers on the main actor.
        let reply = await Task.detached {
            client.send(.hello(protocolVersion: ControlProtocol.version))
            let hello = client.next()
            guard case .state(ControlPart.workspaces, _) = client.nextWorkspaces() else { return (hello, false) }
            return (hello, true)
        }.value
        #expect(reply.0 == .hello(protocolVersion: ControlProtocol.version))
        #expect(reply.1, "no workspaces part came")
    }

    /// Box for what the window's callback saw, read after `start` returned.
    private final class Seen: @unchecked Sendable {
        var calls = 0
        var mcpStatus: MCPServerStatus?
        var client: ControlSocketClient?
        var connectError: (any Error)?
    }

    /// `start` starts the core and passes the window's callback through: it is called
    /// once the core's control socket listens and before the MCP host has started.
    /// Inside the callback the status is still `stopped` and a client connects to the
    /// socket. That client is then served. A second start makes nothing new and calls
    /// the callback again.
    ///
    /// Not on the main actor: the client's reads block, and the session answers there.
    @Test func whenControlIsUpComesAfterTheSocketAndBeforeTheMCPHost() async throws {
        let (pair, runtime) = try await MainActor.run {
            let pair = try TestCore()
            return (pair, ServerRuntime(core: pair.core))
        }
        let store = await pair.core.store
        let path = await runtime.endpoints.control
        let panes = await pair.terminals.panes
        let seen = Seen()
        await runtime.start(panes: panes, whenControlIsUp: {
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
        await runtime.start(panes: panes, whenControlIsUp: { seen.calls += 1 })
        #expect(seen.calls == 2)
        #expect(await pair.core.servers === servers)
        #expect(await servers.localControlServer?.isRunning == true)

        await pair.end()
        #expect(!isSocket(path))
    }

    /// The headline with real parts: the test host's own core holds the sandbox's lock,
    /// so a second runtime made the launch's way hosts none and is a window on that
    /// core. Its local store connects to the host's control socket and is sent the
    /// `settings` part with the server's `server`, and starting and tearing the window
    /// down removes nothing of the host's.
    @Test @MainActor func aSecondRuntimeIsAWindowOnTheHostsCore() async throws {
        let hosts = CoreRuntime.defaultEndpoints(in: SettingsDirectory.url)
        try #require(!hosts.control.isEmpty)
        // The launch may still be under way when the first test runs.
        await controlUntil("the host's control socket") { isSocket(hosts.control) }

        let window = ServerRuntime()
        try #require(!window.hostsCore)
        #expect(window.failure == nil)
        #expect(window.endpoints == hosts)

        let store = WorkspaceStore.local(path: { window.endpoints.control },
                                         requestTimeout: .seconds(10), retryDelay: .seconds(3600))
        defer { store.stop() }
        var calls = 0
        await window.start(panes: nil, whenControlIsUp: {
            calls += 1
            store.start()
        })
        #expect(calls == 1)
        await controlUntil("the host's settings part") { store.settings?.server != nil }
        #expect(store.settings?.server != nil)

        TerminalQuitTeardown.run(closePanes: {}, stopCore: window.stopCore)
        #expect(isSocket(hosts.control))
        #expect(isSocket(hosts.stream))
    }

    /// A runtime that hosts its core starts it: the control socket listens, and what
    /// the window is handed is the core's.
    @Test @MainActor func aRuntimeThatHostsStartsItsCore() async throws {
        let pair = try TestCore()
        let runtime = ServerRuntime(core: pair.core)
        #expect(runtime.hostsCore)
        #expect(runtime.failure == nil)
        #expect(runtime.endpoints == pair.core.endpoints)
        await runtime.start(panes: pair.terminals.panes)
        #expect(isSocket(runtime.endpoints.control))
        await pair.end()
    }

    /// The settings directory's lock is held by another app's core: this app hosts
    /// none and is a window on that one, through the directory's sockets. That is no
    /// failure, the window's local store is started all the same, and the quit
    /// teardown is made (it closes the window's panes).
    @Test @MainActor func aHeldLockMakesAWindowOnTheOtherCore() async {
        let endpoints = testCoreEndpoints(prefix: "sr")
        let runtime = ServerRuntime(make: { throw ServerLockError.held }, endpoints: endpoints)
        #expect(!runtime.hostsCore)
        #expect(runtime.failure == nil)
        #expect(runtime.endpoints == endpoints)
        var calls = 0
        await runtime.start(panes: nil, whenControlIsUp: { calls += 1 })
        #expect(calls == 1)
        #expect(runtime.quitTeardown != nil)
    }

    /// Any other failure to take the lock is said in the window's own alert, and the
    /// local store is still started, so the section says it is unreachable.
    @Test @MainActor func anotherLockFailureIsTheWindowsSentence() async throws {
        let endpoints = testCoreEndpoints(prefix: "sr")
        let runtime = ServerRuntime(make: { throw ServerLockError.failed(EACCES) }, endpoints: endpoints)
        #expect(!runtime.hostsCore)
        let failure = try #require(runtime.failure)
        #expect(failure.hasPrefix("Could not start the server: "))
        #expect(failure == "Could not start the server: could not lock server.lock (\(String(cString: strerror(EACCES))))")
        #expect(runtime.endpoints == endpoints)
        var calls = 0
        await runtime.start(panes: nil, whenControlIsUp: { calls += 1 })
        #expect(calls == 1)
    }

    /// The quit teardown is made by the first `start`, once: a second start keeps it.
    @Test @MainActor func theQuitTeardownIsMadeOnce() async throws {
        let pair = try TestCore()
        let runtime = ServerRuntime(core: pair.core)
        #expect(runtime.quitTeardown == nil)
        await runtime.start(panes: pair.terminals.panes)
        let teardown = runtime.quitTeardown
        #expect(teardown != nil)
        await runtime.start(panes: pair.terminals.panes)
        #expect(runtime.quitTeardown === teardown)
        await pair.end()
    }

    /// A window on another app's core owns no socket: at quit it closes its panes and
    /// stops nothing, so the other core's socket files are where they were. A runtime
    /// that hosts its core stops it, which unlinks both of its sockets.
    @Test @MainActor func aWindowOnAnotherCoreStopsNothingAtQuit() async throws {
        let endpoints = testCoreEndpoints(prefix: "sr")
        for path in [endpoints.control, endpoints.stream] {
            try #require(FileManager.default.createFile(atPath: path, contents: Data()))
        }
        defer {
            unlink(endpoints.control)
            unlink(endpoints.stream)
        }
        let window = ServerRuntime(make: { throw ServerLockError.held }, endpoints: endpoints)
        var closes = 0
        TerminalQuitTeardown.run(closePanes: { closes += 1 }, stopCore: window.stopCore)
        #expect(closes == 1)
        #expect(FileManager.default.fileExists(atPath: endpoints.control))
        #expect(FileManager.default.fileExists(atPath: endpoints.stream))

        let pair = try TestCore()
        let host = ServerRuntime(core: pair.core)
        await host.start(panes: nil)
        #expect(isSocket(host.endpoints.control))
        TerminalQuitTeardown.run(closePanes: {}, stopCore: host.stopCore)
        #expect(!FileManager.default.fileExists(atPath: host.endpoints.control))
        #expect(!FileManager.default.fileExists(atPath: host.endpoints.stream))
        await pair.end()
    }
}
