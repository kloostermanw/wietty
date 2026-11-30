import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The control channel's part of the runtime. `start` itself is not run here: it
/// also binds the MCP port and installs the quit observer, in a process that is the
/// app and has done both already. That the app's own `start` serves the socket is
/// seen on the host's socket instead.
@Suite struct ServerRuntimeTests {
    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    @MainActor
    private func makeStore() -> ProjectStore {
        ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                     service: FakeTerminalService(), gitProvider: FakeGitInfoProvider())
    }

    /// With remote access off the local server runs all the same, and what the
    /// quit teardown calls ends its client and unlinks its socket.
    @Test func theControlServerRunsWithRemoteAccessOffAndStopsAtTeardown() async throws {
        let path = NSTemporaryDirectory() + "srt-\(UUID().uuidString.prefix(8)).sock"
        let (runtime, store) = await MainActor.run { (ServerRuntime(), makeStore()) }
        #expect(await !store.remoteEnabled)

        await runtime.startControl(store: store, path: path)
        #expect(await runtime.localControlServer?.isRunning == true)
        #expect(await runtime.localControlServer?.path == path)
        #expect(isSocket(path))
        let client = try ControlSocketClient(path: path)
        client.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(client.next() == .hello(protocolVersion: ControlProtocol.version))
        let state = await runtime.controlSource?.parts()[ControlPart.workspaces]
        #expect(client.next() == .state(part: ControlPart.workspaces, value: try #require(state)))

        // As the quit teardown runs it.
        await MainActor.run {
            TerminalQuitTeardown.run(stopControl: { runtime.stopControl() },
                                     closeRemotePanes: {}, shutDownStack: {})
        }
        #expect(client.endsWithNothing())
        #expect(!isSocket(path))
        #expect(await runtime.localControlServer == nil)
        #expect(await runtime.controlSource?.subscriberCount == 0)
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
        guard case .state(ControlPart.workspaces, _) = client.next() else {
            Issue.record("no workspaces part came")
            return
        }
    }

    /// One source and one dispatcher for the runtime's life: a second start, and a
    /// start after a stop, keep the ones there are.
    @Test func theSourceAndTheDispatcherAreMadeOnce() async throws {
        let path = NSTemporaryDirectory() + "srt-\(UUID().uuidString.prefix(8)).sock"
        try await MainActor.run {
            let runtime = ServerRuntime()
            let store = makeStore()
            runtime.startControl(store: store, path: path)
            let source = try #require(runtime.controlSource)
            let dispatcher = try #require(runtime.controlDispatcher)
            let server = try #require(runtime.localControlServer)

            runtime.startControl(store: store, path: path)
            #expect(runtime.localControlServer === server)

            runtime.stopControl()
            runtime.startControl(store: store, path: path)
            #expect(runtime.controlSource === source)
            #expect(runtime.controlDispatcher === dispatcher)
            #expect(runtime.localControlServer?.isRunning == true)
            runtime.stopControl()
        }
        #expect(!isSocket(path))
    }

    /// A socket that cannot be bound leaves no server, and the pieces task 8 hands
    /// to the remote server are there all the same.
    @Test func aSocketThatCannotBeBoundLeavesNoServer() async {
        await MainActor.run {
            let runtime = ServerRuntime()
            runtime.startControl(store: makeStore(), path: "relative/path.sock")
            #expect(runtime.localControlServer == nil)
            #expect(runtime.controlSource != nil)
            #expect(runtime.controlDispatcher != nil)
        }
    }
}
