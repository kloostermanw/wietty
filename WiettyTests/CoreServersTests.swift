import Darwin
import Foundation
import Observation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The defaults suites one test made, emptied when the test ends, so no run leaves a
/// token or a setting in `~/Library/Preferences` (an empty file stays).
final class DefaultsSuites: @unchecked Sendable {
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

/// Whether something accepts a TCP connection on 127.0.0.1 at `port`.
func loopbackAccepts(port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

/// A listening socket on 127.0.0.1, on a port the system chose, held until `close()`.
final class HeldLoopbackPort {
    let fd: Int32
    let port: Int

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(fd, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        try #require(named == 0)
        self.fd = fd
        port = Int(UInt16(bigEndian: addr.sin_port))
    }

    func close() { Darwin.close(fd) }
}

/// The value `store.mcpStatus` held before each change of it, in order. Read in the
/// observation's `onChange`, which runs in the property's `willSet`, so no value is
/// missed however close together the changes come: a status that was there and was
/// replaced is in the list.
@MainActor
final class MCPStatusTrail {
    private(set) var replaced: [MCPServerStatus] = []
    private let store: ProjectStore

    init(store: ProjectStore) {
        self.store = store
        arm()
    }

    func clear() { replaced.removeAll() }

    private func arm() {
        withObservationTracking {
            _ = store.mcpStatus
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.replaced.append(self.store.mcpStatus)
                self.arm()
            }
        }
    }
}

/// The servers the core runs and how they follow the store's settings, on stores of
/// their own defaults suites, 127.0.0.1 and ports the system chooses. The MCP host is
/// started on port 0 too, so it never takes the app's own.
///
/// Not on the main actor as a whole: a raw socket client's bounded waits must not
/// hold the actor the sessions answer on.
@Suite struct CoreServersTests {
    private let suites = DefaultsSuites()

    private func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    private func socketPath() -> String {
        NSTemporaryDirectory() + "csv-\(UUID().uuidString.prefix(8)).sock"
    }

    @MainActor
    private func makeStore() -> ProjectStore {
        ProjectStore(defaults: suites.make(),
                     service: FakeTerminalService(), gitProvider: FakeGitInfoProvider())
    }

    /// A store, a stack for its streamer, and the servers on loopback with the remote
    /// server and the MCP host on ports the system chooses.
    @MainActor
    private struct Rig {
        let store: ProjectStore
        let stack: TerminalStack
        let servers: CoreServers
        let path: String

        init(store: ProjectStore, path: String, remotePort: Int? = 0) {
            self.store = store
            self.path = path
            stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil)
            servers = CoreServers(store: store, streamer: stack.streamer,
                                  remoteHost: "127.0.0.1", remotePort: remotePort, mcpPort: 0)
        }

        /// Everything stopped and awaited, the MCP host's port let go of.
        func end() async {
            await servers.stop()
            stack.ghostty.shutDown()
        }
    }

    @MainActor
    private func rig(remotePort: Int? = 0) -> Rig {
        Rig(store: makeStore(), path: socketPath(), remotePort: remotePort)
    }

    private static func running(_ status: MCPServerStatus) -> Int? {
        if case let .running(port) = status { return port }
        return nil
    }

    // MARK: - Starting

    /// With remote access off, `start()` leaves no remote server, the control server
    /// runs, and the MCP host comes up.
    @Test @MainActor func startWithRemoteAccessOffLeavesNoRemoteServer() async {
        let rig = rig()
        #expect(!rig.store.remoteEnabled)
        rig.servers.startControl(path: rig.path)
        await rig.servers.start()
        await rig.servers.settled()

        #expect(!rig.servers.remoteIsRunning)
        #expect(rig.servers.remoteBoundPort == nil)
        #expect(rig.servers.localControlServer?.isRunning == true)
        await controlUntil("the MCP host running") { Self.running(rig.store.mcpStatus) != nil }
        await rig.end()
    }

    // MARK: - Following remote access

    /// Turning remote access on binds a server and turning it off unbinds it.
    @Test @MainActor func remoteAccessOnBindsAndOffUnbinds() async throws {
        let rig = rig()
        await rig.servers.start()

        rig.store.remoteEnabled = true
        await rig.servers.settled()
        #expect(rig.servers.remoteIsRunning)
        await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
        let port = try #require(rig.servers.remoteBoundPort)
        #expect(loopbackAccepts(port: port))

        rig.store.remoteEnabled = false
        await rig.servers.settled()
        #expect(!rig.servers.remoteIsRunning)
        #expect(rig.servers.remoteBoundPort == nil)
        await controlUntil("the old port refusing") { !loopbackAccepts(port: port) }
        await rig.end()
    }

    /// A port change while the server runs makes a new server, and the old one lets go
    /// of its port.
    @Test @MainActor func aRemotePortChangeWhileRunningRebinds() async throws {
        let rig = rig()
        rig.store.remoteEnabled = true
        await rig.servers.start()
        await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
        let first = try #require(rig.servers.remoteServer)
        let port = try #require(rig.servers.remoteBoundPort)

        rig.store.remotePort = rig.store.remotePort == 40001 ? 40002 : 40001
        await rig.servers.settled()
        let second = try #require(rig.servers.remoteServer)
        #expect(second !== first)
        await controlUntil("the new server listening") { rig.servers.remoteBoundPort != nil }
        await controlUntil("the old port refusing") { !loopbackAccepts(port: port) }
        #expect(rig.servers.remoteBoundPort != port)
        #expect(rig.servers.remoteStarts == 2)
        await rig.end()
    }

    /// The same change while remote access is off changes nothing.
    @Test @MainActor func aRemotePortChangeWhileOffChangesNothing() async {
        let rig = rig()
        await rig.servers.start()
        await rig.servers.settled()
        let errorBefore = rig.store.remoteStartupError

        rig.store.remotePort = rig.store.remotePort == 40001 ? 40002 : 40001
        await rig.servers.settled()
        #expect(rig.servers.remoteServer == nil)
        #expect(rig.servers.remoteStarts == 0)
        #expect(rig.store.remoteStartupError == errorBefore)
        await rig.end()
    }

    /// A port somebody else holds ends in `remoteStartupError`, and turning remote
    /// access off clears it.
    @Test @MainActor func aBindThatFailsIsReportedAndClearedByTurningOff() async throws {
        let held = try HeldLoopbackPort()
        defer { held.close() }
        let rig = rig(remotePort: nil)
        rig.store.remotePort = held.port
        await rig.servers.start()

        rig.store.remoteEnabled = true
        await rig.servers.settled()
        await controlUntil("the bind failing") { rig.store.remoteStartupError != nil }
        #expect(rig.servers.remoteBoundPort == nil)

        rig.store.remoteEnabled = false
        await rig.servers.settled()
        #expect(rig.store.remoteStartupError == nil)
        #expect(!rig.servers.remoteIsRunning)
        await rig.end()
    }

    /// On, off, on in one turn of the main actor ends with one server bound, made once.
    @Test @MainActor func onOffOnInOneTurnEndsBoundOnce() async {
        let rig = rig()
        await rig.servers.start()

        rig.store.remoteEnabled = true
        rig.store.remoteEnabled = false
        rig.store.remoteEnabled = true
        await rig.servers.settled()
        #expect(rig.servers.remoteIsRunning)
        #expect(rig.servers.remoteStarts == 1)
        await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
        await rig.end()
    }

    /// Off, on, off in one turn ends with none: the one that ran is gone and nothing
    /// new was made.
    @Test @MainActor func offOnOffInOneTurnEndsUnbound() async throws {
        let rig = rig()
        rig.store.remoteEnabled = true
        await rig.servers.start()
        await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
        let port = try #require(rig.servers.remoteBoundPort)

        rig.store.remoteEnabled = false
        rig.store.remoteEnabled = true
        rig.store.remoteEnabled = false
        await rig.servers.settled()
        #expect(!rig.servers.remoteIsRunning)
        #expect(rig.servers.remoteStarts == 1)
        await controlUntil("the old port refusing") { !loopbackAccepts(port: port) }
        await rig.end()
    }

    /// A change made inside a step, after the step has read the setting, is not lost:
    /// the observation the step armed before reading catches it, and the next step
    /// applies it, once. The write is made deterministically at that point, from the
    /// `willSet` of `store.remoteStartupError`, which the start's step clears right
    /// after it read `remoteEnabled` as off.
    @Test @MainActor func aChangeMadeInsideAStepAfterItsReadIsNotLost() async {
        let rig = rig()
        let store = rig.store
        store.remoteStartupError = "left over"
        withObservationTracking {
            _ = store.remoteStartupError
        } onChange: {
            MainActor.assumeIsolated { store.remoteEnabled = true }
        }

        await rig.servers.start()
        await rig.servers.settled()
        #expect(store.remoteEnabled)
        #expect(rig.servers.remoteIsRunning)
        #expect(rig.servers.remoteStarts == 1)
        await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
        await rig.end()
    }

    // MARK: - Following the MCP port

    /// A change of `mcpPort` takes the host to running on the new port.
    @Test @MainActor func anMCPPortChangeRestartsTheHostOnTheNewPort() async throws {
        let rig = rig()
        await rig.servers.start()
        await controlUntil("the MCP host running") { Self.running(rig.store.mcpStatus) != nil }
        let host = try #require(rig.servers.mcpHost)

        // A free port: let the system choose one, then let it go.
        let probe = try HeldLoopbackPort()
        probe.close()
        rig.store.mcpPort = probe.port
        await rig.servers.settled()
        await controlUntil("the MCP host running on the new port") {
            Self.running(rig.store.mcpStatus) == probe.port
        }
        #expect(rig.servers.mcpHost === host)
        await rig.end()
    }

    /// `settings.restart_mcp` through the servers' own dispatcher restarts their MCP
    /// host: the status goes through `starting` again.
    @Test @MainActor func restartMCPThroughTheDispatcherRestartsTheHost() async throws {
        let rig = rig()
        rig.servers.startControl(path: rig.path)
        await rig.servers.start()
        await controlUntil("the host running") { Self.running(rig.store.mcpStatus) != nil }
        let trail = MCPStatusTrail(store: rig.store)

        let answer = await rig.servers.controlDispatcher.handle(
            method: ControlMethod.settingsRestartMCP, params: Data("{}".utf8), local: true)
        if case let .success(data) = answer { #expect(data == ControlJSON.emptyObject) } else { Issue.record("not an empty success") }

        await rig.servers.settled()
        await controlUntil("the host running again") {
            trail.replaced.contains { if case .starting = $0 { true } else { false } }
                && Self.running(rig.store.mcpStatus) != nil
        }
        #expect(trail.replaced.contains(.stopped))
        await rig.end()
    }

    // MARK: - The local control server is not a setting

    /// A change of each of the three settings leaves the local control server the same
    /// object, and a local `WorkspaceStore` on it connected.
    @Test @MainActor func noSettingTouchesTheLocalControlServer() async throws {
        let rig = rig()
        rig.servers.startControl(path: rig.path)
        await rig.servers.start()
        let server = try #require(rig.servers.localControlServer)
        let path = rig.path
        let client = WorkspaceStore.local(path: { path }, requestTimeout: .seconds(10), retryDelay: .milliseconds(50))
        defer { client.stop() }
        client.start()
        await controlUntil("the local store connecting") { client.state == .connected }
        let probe = try HeldLoopbackPort()
        probe.close()

        rig.store.remoteEnabled = true
        await rig.servers.settled()
        await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
        rig.store.remotePort = rig.store.remotePort == 40001 ? 40002 : 40001
        await rig.servers.settled()
        rig.store.mcpPort = probe.port
        await rig.servers.settled()
        await controlUntil("the MCP host on the new port") { Self.running(rig.store.mcpStatus) == probe.port }
        rig.store.remoteEnabled = false
        await rig.servers.settled()

        #expect(rig.servers.localControlServer === server)
        #expect(server.isRunning)
        // The settings part of that last change reaching the client says the link
        // carried it, and is the same link.
        await controlUntil("the settings arriving") {
            client.settings?.remote.enabled == false && client.settings?.mcp.port == probe.port
        }
        #expect(client.state == .connected)
        await rig.end()
    }

    /// `settings.update` through the dispatcher drives the same: a local store asks for
    /// remote access, a server is bound, and the state says it is on with no error.
    @Test @MainActor func settingsUpdateOverTheChannelStartsTheRemoteServer() async throws {
        let rig = rig()
        rig.servers.startControl(path: rig.path)
        await rig.servers.start()
        let path = rig.path
        let client = WorkspaceStore.local(path: { path }, requestTimeout: .seconds(10), retryDelay: .milliseconds(50))
        defer { client.stop() }
        client.start()
        await controlUntil("the local store connecting") { client.state == .connected }

        try await client.updateSettings(SettingsUpdateParams(remoteEnabled: true))
        await rig.servers.settled()
        #expect(rig.servers.remoteIsRunning)
        await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
        await controlUntil("the state saying so") { client.settings?.remote.enabled == true }
        #expect(client.settings?.remote.error == nil)
        await rig.end()
    }

    // MARK: - The control channel (moved from `ServerRuntimeTests`)

    /// With remote access off the local server runs all the same, and what the quit
    /// teardown calls ends its client and unlinks its socket.
    @Test func theControlServerRunsWithRemoteAccessOffAndStopsAtTeardown() async throws {
        let path = socketPath()
        let (servers, store, stack) = await MainActor.run {
            let store = makeStore()
            let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil)
            return (CoreServers(store: store, streamer: stack.streamer, mcpPort: 0), store, stack)
        }
        #expect(await !store.remoteEnabled)

        await servers.startControl(path: path)
        #expect(await servers.localControlServer?.isRunning == true)
        #expect(await servers.localControlServer?.path == path)
        #expect(isSocket(path))
        let client = try ControlSocketClient(path: path)
        client.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(client.next() == .hello(protocolVersion: ControlProtocol.version))
        let state = await servers.controlSource.parts()[ControlPart.workspaces]
        #expect(client.nextWorkspaces() == .state(part: ControlPart.workspaces, value: try #require(state)))

        // As the quit teardown runs it.
        await MainActor.run {
            TerminalQuitTeardown.run(stopControl: { servers.stopControl() },
                                     closePanes: {}, shutDownStack: {})
        }
        #expect(client.endsWithNothing())
        #expect(!isSocket(path))
        #expect(await servers.localControlServer == nil)
        #expect(await servers.controlSource.subscriberCount == 0)
        await MainActor.run { stack.ghostty.shutDown() }
    }

    /// One source and one dispatcher for the object's life: a second start, and a
    /// start after a stop, keep the ones there are.
    @Test @MainActor func theSourceAndTheDispatcherAreMadeOnce() async throws {
        let rig = rig()
        rig.servers.startControl(path: rig.path)
        let source = rig.servers.controlSource
        let dispatcher = rig.servers.controlDispatcher
        let server = try #require(rig.servers.localControlServer)

        rig.servers.startControl(path: rig.path)
        #expect(rig.servers.localControlServer === server)

        rig.servers.stopControl()
        rig.servers.startControl(path: rig.path)
        #expect(rig.servers.controlSource === source)
        #expect(rig.servers.controlDispatcher === dispatcher)
        #expect(rig.servers.localControlServer?.isRunning == true)
        rig.servers.stopControl()
        #expect(!isSocket(rig.path))
        rig.stack.ghostty.shutDown()
    }

    /// A socket that cannot be bound leaves no server, and the pieces the remote server
    /// is handed are there all the same.
    @Test @MainActor func aSocketThatCannotBeBoundLeavesNoServer() async {
        let rig = rig()
        rig.servers.startControl(path: "relative/path.sock")
        #expect(rig.servers.localControlServer == nil)
        #expect(rig.servers.controlEvents != nil)
        // The source and the dispatcher are made with the object, and the dispatcher
        // reaches it for `settings.restart_mcp`.
        _ = rig.servers.controlSource
        _ = rig.servers.controlDispatcher
        rig.stack.ghostty.shutDown()
    }

    /// The remote server is handed the servers' own source and dispatcher, at its first
    /// start and at the new server a port change makes. On 127.0.0.1 and a port the
    /// system chooses, with the token of a store on a suite of its own.
    @Test @MainActor func theRemoteServerServesTheControlChannel() async throws {
        let rig = rig()
        rig.store.remoteEnabled = true
        await rig.servers.start()
        var clients: [ControlWebSocketClient] = []
        defer { clients.forEach { $0.close() } }

        for restart in [false, true] {
            if restart {
                rig.store.remotePort = rig.store.remotePort == 40001 ? 40002 : 40001
                await rig.servers.settled()
            }
            // The restart ended the session of the client before it.
            #expect(rig.servers.controlSource.subscriberCount == 0)
            await controlUntil("the remote server listening") { rig.servers.remoteBoundPort != nil }
            let port = try #require(rig.servers.remoteBoundPort)
            let token = rig.store.remoteToken.value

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
            let state = rig.servers.controlSource.parts()[ControlPart.workspaces]
            #expect(try await client.nextWorkspaces() == .state(part: ControlPart.workspaces, value: try #require(state)))
            await controlUntil("the session subscribing to the servers' source") {
                rig.servers.controlSource.subscriberCount == 1
            }
        }

        rig.store.remoteEnabled = false
        await rig.servers.settled()
        #expect(rig.servers.remoteBoundPort == nil)
        #expect(rig.servers.controlSource.subscriberCount == 0)
        await rig.end()
    }

    /// One hub, handed to both transports: a store event reaches a client of the socket
    /// and a client of the WebSocket, `show_terminal` only the first, and the hub has one
    /// subscriber for each.
    @Test func theTwoTransportsShareOneEventHub() async throws {
        let path = socketPath()
        let rig = await MainActor.run {
            let rig = Rig(store: makeStore(), path: path)
            rig.store.remoteEnabled = true
            return rig
        }
        let store = rig.store
        let servers = rig.servers
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let row = try await MainActor.run {
            try store.addProject(url: folder)
            servers.startControl(path: path)
            return store.projects[0]
        }
        let opened = try await store.openSessionThrowing(for: row, kind: .terminal, show: false)
        await servers.start()
        let hub = try #require(await servers.controlEvents)
        #expect(await servers.controlEvents === hub)

        let socket = try ControlSocketClient(path: path)
        socket.send(.hello(protocolVersion: ControlProtocol.version))
        #expect(socket.next() == .hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the remote server listening") { servers.remoteBoundPort != nil }
        let port = try #require(await servers.remoteBoundPort)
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
        #expect(await servers.controlSource.subscriberCount == 2)

        // Remote access off, then the control server and with it the hub, whose
        // handler leaves the store's sink.
        await MainActor.run { store.remoteEnabled = false }
        await servers.settled()
        await MainActor.run {
            let handlers = store.events.handlerCount
            servers.stopControl()
            #expect(servers.controlEvents == nil)
            #expect(hub.subscriberCount == 0)
            #expect(store.events.handlerCount == handlers - 1)
        }
        await rig.end()
    }
}
