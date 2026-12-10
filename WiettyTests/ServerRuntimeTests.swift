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
        var client: ControlSocketClient?
        var connectError: (any Error)?
    }

    /// `start` calls `whenControlIsUp` once the socket listens and before the MCP host
    /// has started: inside the callback the status is still `stopped` and a client
    /// connects to the socket. That client is then served.
    @Test func whenControlIsUpComesAfterTheSocketAndBeforeTheMCPHost() async throws {
        let path = NSTemporaryDirectory() + "srt-\(UUID().uuidString.prefix(8)).sock"
        let seen = Seen()
        let (runtime, store, stack) = await MainActor.run {
            (ServerRuntime(controlPath: path, remoteHost: "127.0.0.1", remotePort: 0, mcpPort: 0),
             ProjectStore(defaults: suites.make(),
                          service: FakeTerminalService(), gitProvider: FakeGitInfoProvider()),
             TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil))
        }
        await runtime.start(store: store, terminals: stack, whenControlIsUp: {
            seen.calls += 1
            seen.mcpStatus = store.mcpStatus
            // A connect only: the session answers on this actor, so no reply is
            // waited for here.
            do { seen.client = try ControlSocketClient(path: path) } catch { seen.connectError = error }
        })
        #expect(seen.calls == 1)
        #expect(seen.mcpStatus == .stopped)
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
        await runtime.start(store: store, terminals: stack, whenControlIsUp: { seen.calls += 1 })
        #expect(seen.calls == 2)
        #expect(await runtime.servers === servers)
        #expect(await servers.mcpHost === host)
        #expect(await servers.localControlServer?.isRunning == true)

        await servers.stop()
        #expect(!isSocket(path))
        await MainActor.run { stack.ghostty.shutDown() }
    }
}
