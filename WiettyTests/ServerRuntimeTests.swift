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

    /// The defaults suites one test made, emptied when the test ends, so no run
    /// leaves a token or a setting in `~/Library/Preferences` (an empty file stays).
    private final class Suites: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []

        func make() -> UserDefaults {
            let name = "test.\(UUID().uuidString)"
            lock.withLock { names.append(name) }
            return UserDefaults(suiteName: name)!
        }

        deinit {
            for name in names { UserDefaults().removePersistentDomain(forName: name) }
        }
    }

    private let suites = Suites()

    @MainActor
    private func makeStore() -> ProjectStore {
        ProjectStore(defaults: suites.make(),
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
        #expect(client.nextWorkspaces() == .state(part: ControlPart.workspaces, value: try #require(state)))

        // As the quit teardown runs it.
        await MainActor.run {
            TerminalQuitTeardown.run(stopControl: { runtime.stopControl() },
                                     closePanes: {}, shutDownStack: {})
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
        guard case .state(ControlPart.workspaces, _) = client.nextWorkspaces() else {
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

    /// `settings.restart_mcp` through the runtime's own dispatcher restarts its MCP host: the
    /// status goes through `starting` again.
    @Test @MainActor func restartMCPThroughTheDispatcherRestartsTheHost() async throws {
        let runtime = ServerRuntime()
        let store = makeStore()
        runtime.startControl(store: store, path: NSTemporaryDirectory() + "srt-\(UUID().uuidString.prefix(8)).sock")
        defer { runtime.stopControl() }
        var statuses: [MCPServerStatus] = []
        let host = MCPServerHost(router: MCPToolRouter(store: store, port: 0), port: 0,
                                 onStatusChange: { statuses.append($0) })
        runtime.mcpHost = host
        defer { Task { await host.stop() } }
        await host.start()
        await controlUntil("the host running") { if case .running = host.status { true } else { false } }
        statuses.removeAll()

        let answer = await runtime.controlDispatcher?.handle(
            method: ControlMethod.settingsRestartMCP, params: Data("{}".utf8), local: true)
        if case let .success(data)? = answer { #expect(data == ControlJSON.emptyObject) } else { Issue.record("not an empty success") }

        await controlUntil("the host starting again") {
            statuses.contains { if case .starting = $0 { true } else { false } }
        }
        await controlUntil("the host running again") { if case .running = host.status { true } else { false } }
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

    /// The remote server is handed the runtime's own source and dispatcher, at its
    /// first start and at the restart a port change makes. On 127.0.0.1 and a port
    /// the system chooses, with the token of a store on a suite of its own.
    @Test @MainActor func theRemoteServerServesTheRuntimesControlChannel() async throws {
        let runtime = ServerRuntime(remoteHost: "127.0.0.1", remotePort: 0)
        let store = makeStore()
        let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil)
        defer { stack.ghostty.shutDown() }
        store.remoteEnabled = true
        var clients: [ControlWebSocketClient] = []
        defer { clients.forEach { $0.close() } }

        for restart in [false, true] {
            await runtime.syncRemote(store: store, terminals: stack, forceRestart: restart)
            // The restart ended the session of the client before it.
            #expect(runtime.controlSource?.subscriberCount == 0)
            await controlUntil("the remote server listening") { runtime.remoteBoundPort != nil }
            let port = try #require(runtime.remoteBoundPort)
            let token = store.remoteToken.value

            var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/api/hello?token=\(token)")))
            request.timeoutInterval = 10
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (body, response) = try await session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: body, as: UTF8.self) == #"{"protocol":1}"#)

            let url = try #require(URL(string: "ws://127.0.0.1:\(port)/control?token=\(token)&protocol=1"))
            let client = ControlWebSocketClient(url: url)
            clients.append(client)
            try await client.send(.hello(protocolVersion: ControlProtocol.version))
            #expect(try await client.next() == .hello(protocolVersion: ControlProtocol.version))
            let state = runtime.controlSource?.parts()[ControlPart.workspaces]
            #expect(try await client.nextWorkspaces() == .state(part: ControlPart.workspaces, value: try #require(state)))
            await controlUntil("the session subscribing to the runtime's source") {
                runtime.controlSource?.subscriberCount == 1
            }
        }

        store.remoteEnabled = false
        await runtime.syncRemote(store: store, terminals: stack)
        #expect(runtime.remoteBoundPort == nil)
        #expect(runtime.controlSource?.subscriberCount == 0)
    }

    /// The runtime makes one hub and hands it to both transports: a store event
    /// reaches a client of the socket and a client of the WebSocket, `show_terminal`
    /// only the first, and the hub has one subscriber for each.
    @Test func theTwoTransportsShareOneEventHub() async throws {
        let path = NSTemporaryDirectory() + "srt-\(UUID().uuidString.prefix(8)).sock"
        let (runtime, store, stack) = await MainActor.run {
            let store = makeStore()
            store.remoteEnabled = true
            return (ServerRuntime(remoteHost: "127.0.0.1", remotePort: 0), store,
                    TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil))
        }
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let row = try await MainActor.run {
            try store.addProject(url: folder)
            runtime.startControl(store: store, path: path)
            return store.projects[0]
        }
        let opened = try await store.openSessionThrowing(for: row, kind: .terminal, show: false)
        await runtime.syncRemote(store: store, terminals: stack)
        let hub = try #require(await runtime.controlEvents)
        #expect(await runtime.controlEvents === hub)

        let socket = try ControlSocketClient(path: path)
        socket.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(socket.next() == .hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the remote server listening") { runtime.remoteBoundPort != nil }
        let port = try #require(await runtime.remoteBoundPort)
        let token = await MainActor.run { store.remoteToken.value }
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/control?token=\(token)&protocol=1"))
        let webSocketClient = ControlWebSocketClient(url: url)
        defer { webSocketClient.close() }
        try await webSocketClient.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(try await webSocketClient.next() == .hello(protocolVersion: ControlProtocol.version))
        await controlUntil("both sessions subscribing to the hub") { hub.subscriberCount == 2 }

        // `show_terminal` for the row's session, then a bell.
        await MainActor.run {
            store.events.emit(.showTerminal(sessionId: opened.sessionId))
            store.handle(.bell(sessionId: opened.sessionId))
        }
        let bell = try ControlEvent.bell(terminal: opened.id).message()
        let show = try ControlEvent.showTerminal(terminal: opened.id).message()

        var local: [ControlMessage] = []
        while let message = socket.next() {
            guard case .event = message else { continue }
            local.append(message)
            if local.count == 2 { break }
        }
        #expect(local == [show, bell])

        var remote: [ControlMessage] = []
        while let message = try await webSocketClient.next() {
            guard case .event = message else { continue }
            remote.append(message)
            if remote.count == 1 { break }
        }
        #expect(remote == [bell])
        #expect(await runtime.controlSource?.subscriberCount == 2)

        // As the other runtime tests end: remote access off, then the control server
        // and with it the hub, whose handler leaves the store's sink.
        await MainActor.run { store.remoteEnabled = false }
        await runtime.syncRemote(store: store, terminals: stack)
        await MainActor.run {
            let handlers = store.events.handlerCount
            runtime.stopControl()
            #expect(runtime.controlEvents == nil)
            #expect(hub.subscriberCount == 0)
            #expect(store.events.handlerCount == handlers - 1)
            stack.ghostty.shutDown()
        }
    }
}
