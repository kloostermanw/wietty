import Foundation
import os
import WiettyCore

/// The servers the app runs, and the teardown that closes its terminals at quit.
///
/// Owned by `WiettyApp` rather than by `ContentView`, which is where all of this
/// used to live. The two coincide today because there is one `Window` scene, so this
/// changes no behaviour on its own. It is here for what comes next: phase 5 has the
/// app find a server process that is already running, start one if there is none,
/// attach, and offer an explicit stop (issue #84). A view cannot be the thing that
/// adopts a process it did not start, and a server whose lifetime is a view's
/// quietly becomes one again the moment a second scene exists.
///
/// In the app target, not the core. What it holds is core, but deciding to run it is
/// composition, and the quit teardown it owns needs AppKit.
@MainActor
@Observable
final class ServerRuntime {
    /// Set by a test only; the launch makes it in `start`.
    package var mcpHost: MCPServerHost?
    private var remoteServer: RemoteServer?
    /// The state of the control channel, encoded once for every client of both
    /// transports. Made with the dispatcher at the first start, and kept.
    private(set) var controlSource: ControlStateSource?
    /// What answers the control channel's requests, for both transports.
    private(set) var controlDispatcher: ControlDispatcher?
    /// The store's events as the channel's, handed to the sessions of both transports.
    /// Made with the source and kept, so there is one per runtime. Its handler in the
    /// store's sink is cancelled by `stopControl()`, which also drops the hub.
    private(set) var controlEvents: ControlEventHub?
    /// The control channel on its Unix socket. It runs whatever the remote access
    /// setting says: this Mac's own window is a client of it.
    private(set) var localControlServer: LocalControlServer?
    /// Closes every terminal when the app quits. Held here so it lives as long as
    /// the servers do, which is as long as the app does.
    private var quitTeardown: TerminalQuitTeardown?
    /// Where `RemoteServer` is bound. Every interface and the port of Settings,
    /// unless a test binds loopback on a port the system chooses.
    @ObservationIgnored private let remoteHost: String
    @ObservationIgnored private let remotePortOverride: Int?

    /// The port the remote server listens on, once it does. For tests.
    var remoteBoundPort: Int? { remoteServer?.boundPort }

    /// - Parameters:
    ///   - remoteHost: the address `RemoteServer` binds. Only a test passes another.
    ///   - remotePort: the port it binds in place of `store.remotePort`. Only a
    ///     test passes one (0, for a port the system chooses).
    init(remoteHost: String = "0.0.0.0", remotePort: Int? = nil) {
        self.remoteHost = remoteHost
        remotePortOverride = remotePort
    }

    /// Brings up everything that should be running at launch.
    ///
    /// Idempotent on the MCP host: one host for the app's life, because a port change
    /// or a Restart restarts this one rather than building another, so only one
    /// server ever reports into `store.mcpStatus`.
    ///
    /// - Parameter whenControlIsUp: called once the control channel's local server
    ///   has been started, before anything here is awaited. The window starts its
    ///   local section's store in it, so that store finds a socket that listens and
    ///   does not wait for the other servers. Called also when the socket could not
    ///   be bound: the store then says so, as an unreachable section.
    func start(store: ProjectStore, terminals: TerminalStack,
               whenControlIsUp: @MainActor () -> Void = {}) async {
        startControl(store: store)
        whenControlIsUp()
        if quitTeardown == nil {
            // A stack that failed to build has no terminal to close, and still a
            // control socket to unlink.
            let stack = terminals.ghostty.ghosttyService != nil ? terminals.ghostty : nil
            quitTeardown = TerminalQuitTeardown(stack: stack, panes: terminals.panes,
                                                stopControl: { [weak self] in self?.stopControl() })
        }
        if mcpHost == nil {
            let host = MCPServerHost(router: MCPToolRouter(store: store, port: store.mcpPort),
                                     port: store.mcpPort,
                                     onStatusChange: { status in store.mcpStatus = status })
            mcpHost = host
            await host.start()
        }
        await syncRemote(store: store, terminals: terminals)
    }

    /// Builds the control channel's one state source and one dispatcher, and starts
    /// its local server. Not a matter of `store.remoteEnabled`: that setting is about
    /// the LAN. Does nothing when the server is there already.
    ///
    /// A socket that cannot be bound is logged and leaves the server nil. The
    /// window's local section is its client, and then shows that it is unreachable.
    ///
    /// - Parameter path: where the socket is. Nil on the real launch:
    ///   `LocalSocketPaths.control()`, a path that names this process. A test passes
    ///   one of its own.
    func startControl(store: ProjectStore, path: String? = nil) {
        guard localControlServer == nil else { return }
        let (source, dispatcher, events) = controlPieces(store: store)
        do {
            let server = LocalControlServer(path: try path ?? LocalSocketPaths.control(),
                                            source: source, dispatcher: dispatcher, events: events)
            try server.start()
            localControlServer = server
        } catch {
            // The error names a path or an errno, nothing a client sent.
            ControlLog.local.error("""
                the local control socket could not be bound: \(String(describing: error), privacy: .public)
                """)
        }
    }

    /// The control channel's one state source, one dispatcher and one event hub, made
    /// at the first call and kept: the local server and `RemoteServer` are both handed
    /// these.
    private func controlPieces(store: ProjectStore) -> (ControlStateSource, ControlDispatcher, ControlEventHub) {
        let source = controlSource ?? ControlStateSource(store: store)
        let dispatcher = controlDispatcher ?? ControlDispatcher(store: store)
        dispatcher.onRestartMCP = { [weak self] in self?.restartMCP() }
        let events = controlEvents ?? ControlEventHub(store: store)
        controlSource = source
        controlDispatcher = dispatcher
        controlEvents = events
        return (source, dispatcher, events)
    }

    /// Stops the control channel's local server, which ends its clients and unlinks
    /// its socket, and stops the event hub, which a later start makes anew. The quit
    /// teardown calls it. The source and the dispatcher stay.
    func stopControl() {
        localControlServer?.stop()
        localControlServer = nil
        controlEvents?.stop()
        controlEvents = nil
    }

    /// Starts or stops `RemoteServer` to match `store.remoteEnabled`. When the port
    /// changes, `forceRestart` tears down the running server first so it rebinds on
    /// the new port. The server serves the control channel from the source, the
    /// dispatcher and the event hub the local control server has.
    func syncRemote(store: ProjectStore, terminals: TerminalStack,
                    forceRestart: Bool = false) async {
        if store.remoteEnabled {
            if forceRestart, remoteServer != nil {
                remoteServer?.stop()
                remoteServer = nil
            }
            if remoteServer == nil {
                store.remoteStartupError = nil
                let (source, dispatcher, events) = controlPieces(store: store)
                let server = RemoteServer(store: store, streamer: terminals.streamer,
                                          token: store.remoteToken, host: remoteHost,
                                          port: remotePortOverride ?? store.remotePort,
                                          control: RemoteControlChannel(source: source, dispatcher: dispatcher, events: events),
                                          onStartupError: { message in store.remoteStartupError = message })
                remoteServer = server
                await server.start()
            }
        } else {
            remoteServer?.stop()
            remoteServer = nil
            // The hub is deliberately left running. It is shared with the panes' own
            // viewers, which reach it through `GhosttyStack.localServer` whether or
            // not this server runs, and its `stop()` cancels the flush timer for
            // good, so stopping it here would leave every later local viewer silent. Tearing the server
            // down closes its sockets anyway, and each socket detaches its own viewer
            // on the way out.
            store.remoteStartupError = nil
        }
    }

    /// Restarts the MCP server on the port it already has. The status bar's and the
    /// Settings tab's Restart.
    func restartMCP() {
        Task { await mcpHost?.restart() }
    }

    /// Restarts the MCP server on a port that has just changed in Settings.
    func setMCPPort(_ port: Int) async {
        await mcpHost?.restart(port: port)
    }
}
