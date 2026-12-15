import Foundation
import Observation
import os
import WiettyShared

/// The servers the core runs, and what keeps them in step with the store's settings.
///
/// It owns the MCP host, the remote server, the control channel's local server and the
/// one state source, dispatcher and event hub both transports are handed. From
/// `start()` on it follows `store.remoteEnabled`, `store.remotePort` and `store.mcpPort`
/// by observation, so a setting takes effect whoever changed it: a client of the
/// control channel through `settings.update`, or the Settings page writing the store.
/// No view is involved.
///
/// **One at a time, in order.** Every change seen is applied by a step of one chain:
/// each step waits for the one before it to finish, and only then reads the store. A
/// change that arrives while a server is starting is applied after that start, against
/// the values the store holds when its step runs, so a fast on, off, on ends with one
/// remote server and off, on, off with none.
///
/// **The local control server is not a setting.** It runs from `startControl` to
/// `stopControl` whatever the settings say, so no change of settings can cut the
/// window off from its own core.
///
/// At quit only the local control server and the hub are stopped (`stopControl`, by
/// the frontend's quit teardown). The MCP host and the remote server die with the
/// process.
@MainActor
package final class CoreServers {
    /// The state of the control channel, encoded once for every client of both
    /// transports. Made with the dispatcher, and kept.
    package private(set) var controlSource: ControlStateSource
    /// What answers the control channel's requests, for both transports.
    package private(set) var controlDispatcher: ControlDispatcher
    /// The store's events as the channel's, handed to the sessions of both transports.
    /// Made at the first need and kept until `stopControl()`, which stops and drops it,
    /// so a later start makes a new one.
    package private(set) var controlEvents: ControlEventHub?
    /// The control channel on its Unix socket. It runs whatever the remote access
    /// setting says: this Mac's own window is a client of it.
    package private(set) var localControlServer: LocalControlServer?
    /// The LAN server, while remote access is on. A failed bind leaves it here, with its
    /// error in `store.remoteStartupError`, until remote access is turned off or its port
    /// changes.
    package private(set) var remoteServer: RemoteServer?
    /// The one MCP host of this object's life, made by `start()`. A port change or a
    /// Restart restarts it rather than building another, so only one server ever
    /// reports into `store.mcpStatus`.
    package private(set) var mcpHost: MCPServerHost?
    /// How many remote servers have been made. For tests.
    package private(set) var remoteStarts = 0

    private let store: ProjectStore
    private let streamer: any ScreenStreaming
    /// Where `RemoteServer` is bound. Every interface and the port of Settings, unless a
    /// test binds loopback on a port the system chooses.
    private let remoteHost: String
    private let remotePortOverride: Int?
    /// The port the MCP host is first started on in place of `store.mcpPort`. A change
    /// of `store.mcpPort` restarts it on the new value all the same.
    private let mcpPortOverride: Int?

    /// Whether `start()` has run, after which the settings are followed.
    private var following = false
    /// Whether an observation of the three settings is armed. One at a time: a step
    /// arms one only when the last has fired.
    private var armed = false
    /// The remote port the running remote server was made for, to tell a port change.
    private var remotePortApplied: Int?
    /// The MCP port the host was last started or restarted for.
    private var mcpPortApplied: Int?
    /// The last step of the chain. Every step awaits the one before it.
    private var tail: Task<Void, Never>?
    /// Steps queued and steps done, so `settled()` knows when the chain is empty.
    private var queued = 0
    private var done = 0

    /// The port the remote server listens on, once it does. For tests.
    package var remoteBoundPort: Int? { remoteServer?.boundPort }
    /// Whether a remote server object is there: remote access is on and has been
    /// applied. Not whether it is bound: a server whose bind failed is kept (with its
    /// error in `store.remoteStartupError`), and this is true for it. `remoteBoundPort`
    /// says whether one listens.
    package var remoteIsRunning: Bool { remoteServer != nil }

    /// - Parameters:
    ///   - remoteHost: the address `RemoteServer` binds in place of 0.0.0.0. Only a test
    ///     passes another.
    ///   - remotePort: the port it binds in place of `store.remotePort`. Only a test
    ///     passes one (0, for a port the system chooses).
    ///   - mcpPort: the port the MCP host first binds in place of `store.mcpPort`. Only
    ///     a test passes one (0), so it never takes the app's own port.
    ///   - serverInfo: what the `settings` part says of this server, or nil for no `server`
    ///     object.
    package init(store: ProjectStore, streamer: any ScreenStreaming,
                 remoteHost: String = "0.0.0.0", remotePort: Int? = nil, mcpPort: Int? = nil,
                 serverInfo: ServerInfo? = nil) {
        self.store = store
        self.streamer = streamer
        self.remoteHost = remoteHost
        remotePortOverride = remotePort
        mcpPortOverride = mcpPort
        controlSource = ControlStateSource(store: store, serverInfo: serverInfo)
        controlDispatcher = ControlDispatcher(store: store)
        controlDispatcher.onRestartMCP = { [weak self] in self?.restartMCP() }
    }

    // MARK: - The control channel

    /// Starts the control channel's local server. Synchronous, so the window can connect
    /// at once. Not a matter of `store.remoteEnabled`: that setting is about the LAN.
    /// Does nothing when the server is there already.
    ///
    /// A socket that cannot be bound is logged and leaves the server nil. The window's
    /// local section is its client, and then shows that it is unreachable.
    ///
    /// - Parameter path: where the socket is. `CoreRuntime` passes its endpoints'
    ///   control path (the settings directory's `control.sock`, or its fallback), and a
    ///   test one of its own. Nil names this process (`LocalSocketPaths.control()`).
    package func startControl(path: String? = nil) {
        guard localControlServer == nil else { return }
        do {
            let server = LocalControlServer(path: try path ?? LocalSocketPaths.control(),
                                            source: controlSource, dispatcher: controlDispatcher,
                                            events: events())
            try server.start()
            localControlServer = server
        } catch {
            // The error names a path or an errno, nothing a client sent.
            ControlLog.local.error("""
                the local control socket could not be bound: \(String(describing: error), privacy: .public)
                """)
        }
    }

    /// The event hub both transports are handed, made when there is none.
    private func events() -> ControlEventHub {
        if let controlEvents { return controlEvents }
        let hub = ControlEventHub(store: store)
        controlEvents = hub
        return hub
    }

    /// Stops the control channel's local server, which ends its clients and unlinks its
    /// socket, and stops the event hub, which a later start makes anew. The quit
    /// teardown calls it. The source and the dispatcher stay.
    package func stopControl() {
        localControlServer?.stop()
        localControlServer = nil
        controlEvents?.stop()
        controlEvents = nil
    }

    // MARK: - The servers that follow the settings

    /// Starts the MCP host, and the remote server when remote access is on, and follows
    /// the settings from then on. Returns once both have been started (a server binds
    /// after that, and reports it in the store). Does nothing the second time.
    package func start() async {
        guard !following else { return }
        following = true
        await enqueue { await $0.apply() }.value
    }

    /// Restarts the MCP host on the port it already has: the Settings page's and the
    /// status bar's Restart, and `settings.restart_mcp`. In the chain, so it never runs
    /// beside a port change.
    package func restartMCP() {
        enqueue { await $0.mcpHost?.restart() }
    }

    /// Resolves when every change of settings seen so far, and every Restart asked for,
    /// has been applied. For tests.
    package func settled() async {
        while done < queued { await tail?.value }
    }

    /// Stops everything this object runs, and waits for the MCP host to let go of its
    /// port. Nothing is followed after it. For tests: the app stops only the control
    /// channel, at quit (`stopControl()`).
    package func stop() async {
        following = false
        await settled()
        stopControl()
        remoteServer?.stop()
        remoteServer = nil
        await mcpHost?.stop()
    }

    /// Puts `step` at the end of the chain, synchronously, and hands back its task. A
    /// step runs only after every step queued before it has finished.
    @discardableResult
    private func enqueue(_ step: @escaping @MainActor (CoreServers) async -> Void) -> Task<Void, Never> {
        let previous = tail
        queued += 1
        let next = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            await step(self)
            self.done += 1
        }
        tail = next
        return next
    }

    /// Arms one observation of the three settings, if none is armed. It fires once, at
    /// the first change of any of them (in its `willSet`, so before the value is
    /// there), and queues a step, which arms the next observation before it reads the
    /// store. A change made between the firing and that step is not observed, and need
    /// not be: the step reads the store after it.
    private func observe() {
        guard following, !armed else { return }
        armed = true
        withObservationTracking {
            _ = store.remoteEnabled
            _ = store.remotePort
            _ = store.mcpPort
        } onChange: { [weak self] in
            // The store is main actor isolated, so its setters, and with them this,
            // run on the main actor. Queued at once rather than after a hop, so a
            // `settled()` right after a change waits for it.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.armed = false
                guard self.following else { return }
                self.enqueue { await $0.apply() }
            }
        }
    }

    /// One step: arms the next observation, then brings the servers to what the store
    /// says now. Each decision reads the store when it is made, so a change made while
    /// this awaits is either read here or (having fired the observation) applied by the
    /// next step.
    private func apply() async {
        guard following else { return }
        observe()
        await applyMCP()
        await applyRemote()
    }

    private func applyMCP() async {
        if let mcpHost {
            let port = store.mcpPort
            guard port != mcpPortApplied else { return }
            mcpPortApplied = port
            await mcpHost.restart(port: port)
        } else {
            let store = self.store
            mcpPortApplied = store.mcpPort
            let port = mcpPortOverride ?? store.mcpPort
            let host = MCPServerHost(router: MCPToolRouter(store: store, port: port), port: port,
                                     onStatusChange: { status in store.mcpStatus = status })
            mcpHost = host
            await host.start()
        }
    }

    /// Starts or stops `RemoteServer` to match `store.remoteEnabled`, and makes a new
    /// one when the port changed while it runs. A port changed while it is off changes
    /// nothing until it is turned on. The server serves the control channel from the
    /// source, the dispatcher and the event hub the local control server has.
    private func applyRemote() async {
        let store = self.store
        guard store.remoteEnabled else {
            remoteServer?.stop()
            remoteServer = nil
            remotePortApplied = nil
            // The stream hub is deliberately left running. It is shared with the panes'
            // own viewers, which reach it through `GhosttyStack.localServer` whether or
            // not this server runs, and its `stop()` cancels the flush timer for good,
            // so stopping it here would leave every later local viewer silent. Tearing
            // the server down closes its sockets anyway, and each socket detaches its own
            // viewer on the way out.
            store.remoteStartupError = nil
            return
        }
        if remoteServer != nil, store.remotePort != remotePortApplied {
            remoteServer?.stop()
            remoteServer = nil
        }
        guard remoteServer == nil else { return }
        store.remoteStartupError = nil
        remotePortApplied = store.remotePort
        let server = RemoteServer(store: store, streamer: streamer,
                                  token: store.remoteToken, host: remoteHost,
                                  port: remotePortOverride ?? store.remotePort,
                                  control: RemoteControlChannel(source: controlSource,
                                                                dispatcher: controlDispatcher,
                                                                events: events()),
                                  onStartupError: { message in store.remoteStartupError = message })
        remoteServer = server
        remoteStarts += 1
        // Launches the server and returns: the bind is reported later, by `boundPort`
        // or by the startup error. Awaited here, in the step, so no later step can stop
        // a server that has not started yet.
        await server.start()
    }
}
