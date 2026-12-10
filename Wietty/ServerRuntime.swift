import Foundation
import WiettyCore

/// Composition of the core's servers, and the teardown that closes the terminals at quit.
///
/// Owned by `WiettyApp` rather than by `ContentView`, which is where all of this used to
/// live. It is here for what comes next: phase 5 has the app find a server process that
/// is already running, start one if there is none, attach, and offer an explicit stop
/// (issue #84). A view cannot be the thing that adopts a process it did not start, and a
/// server whose lifetime is a view's quietly becomes one again the moment a second scene
/// exists.
///
/// It holds no server. `CoreServers`, in the core, owns the MCP host, the remote server
/// and the control channel, and follows the store's settings by itself. What stays here
/// is deciding to run it, the order the window depends on, and the quit teardown, which
/// needs AppKit.
@MainActor
@Observable
final class ServerRuntime {
    /// The core's servers, made by `start`. Read only, for tests.
    private(set) var servers: CoreServers?
    /// Closes every terminal when the app quits. Held here so it lives as long as the
    /// servers do, which is as long as the app does.
    private var quitTeardown: TerminalQuitTeardown?
    /// What a test hands `CoreServers` in place of the launch's own: the socket's path,
    /// the remote server's address and port, and the MCP host's first port.
    @ObservationIgnored private let controlPath: String?
    @ObservationIgnored private let remoteHost: String
    @ObservationIgnored private let remotePortOverride: Int?
    @ObservationIgnored private let mcpPortOverride: Int?

    /// - Parameters: what `CoreServers` is made with in place of the launch's values.
    ///   Only a test passes them.
    init(controlPath: String? = nil, remoteHost: String = "0.0.0.0",
         remotePort: Int? = nil, mcpPort: Int? = nil) {
        self.controlPath = controlPath
        self.remoteHost = remoteHost
        remotePortOverride = remotePort
        mcpPortOverride = mcpPort
    }

    /// Brings up everything that should be running at launch. A second call makes
    /// nothing new: it starts the control server again only if it was stopped, and
    /// calls `whenControlIsUp` again, as every call always has.
    ///
    /// - Parameter whenControlIsUp: called once the control channel's local server has
    ///   been started, before anything here is awaited. The window starts its local
    ///   section's store in it, so that store finds a socket that listens and does not
    ///   wait for the other servers. Called also when the socket could not be bound:
    ///   the store then says so, as an unreachable section.
    func start(store: ProjectStore, terminals: TerminalStack,
               whenControlIsUp: @MainActor () -> Void = {}) async {
        let servers = self.servers ?? CoreServers(store: store, streamer: terminals.streamer,
                                                  remoteHost: remoteHost, remotePort: remotePortOverride,
                                                  mcpPort: mcpPortOverride)
        self.servers = servers
        servers.startControl(path: controlPath)
        whenControlIsUp()
        if quitTeardown == nil {
            // A stack that failed to build has no terminal to close, and still a
            // control socket to unlink.
            let stack = terminals.ghostty.ghosttyService != nil ? terminals.ghostty : nil
            quitTeardown = TerminalQuitTeardown(stack: stack, panes: terminals.panes,
                                                stopControl: { [weak servers] in servers?.stopControl() })
        }
        // Does nothing the second time.
        await servers.start()
    }

    /// Restarts the MCP server on the port it already has. The status bar's and the
    /// Settings tab's Restart, until they send `settings.restart_mcp` themselves.
    func restartMCP() {
        servers?.restartMCP()
    }
}
