import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What is left of the runtime: the frontend's hold on the core (make, start, stop) and
/// the quit teardown. The core's launch and its order are `CoreRuntimeTests`', the
/// servers and how they follow the settings `CoreServersTests`'.
@Suite struct ServerRuntimeTests {
    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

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

    /// What the window is handed is the core's: the two sockets it connects to, and
    /// the core's own startup failure (none here).
    @Test @MainActor func theEndpointsAndTheSetupErrorAreTheCores() throws {
        let pair = try TestCore()
        defer { pair.shutDown() }
        let runtime = ServerRuntime(core: pair.core)
        #expect(runtime.endpoints == pair.core.endpoints)
        #expect(runtime.setupError == nil)
        #expect(runtime.setupError == pair.core.setupError)
    }
}
