import Foundation
import WiettyShared

/// Everything Wietty does that needs no window, built and started in one place: the
/// terminal stack, the store and the servers. What a frontend calls of the core is this
/// type's `init`, `start` and `stop`, and what it is handed back is `endpoints`. Phase 5
/// step 2 of issue #84 makes those three a process to find or launch.
///
/// The stack's only startup failure is its stream socket's (`setupError`): libghostty
/// and the bundled helper are the frontend's, and a frontend says what is wrong with
/// them itself.
@MainActor
package final class CoreRuntime {
    /// What a test replaces. The launch passes none.
    package struct Overrides {
        /// Both sockets' paths in place of `LocalSocketPaths`' (which name this process).
        package var endpoints: LocalEndpoints?
        /// The address `RemoteServer` binds.
        package var remoteHost = "0.0.0.0"
        /// The remote server's port in place of the store's (0, a port the system chooses).
        package var remotePort: Int?
        /// The MCP host's first port in place of the store's.
        package var mcpPort: Int?
        /// The store's `UserDefaults`, in place of `TestHost.defaults`.
        package var defaults: UserDefaults?
        /// The store's settings file, in place of the one its defaults resolve to.
        package var config: WiettyConfigFile?
        /// Where the terminal profile is saved and read at the start.
        package var profileFile: TerminalProfileFile?
        /// The monitor the store is handed events by, in place of the stack's.
        package var monitor: (any SessionMonitoring)?
        /// Builds each terminal's model, in place of the real one.
        package var makeScreenModel: (@MainActor (TerminalSize, Int, TerminalProfile, TerminalModelEffects)
                                      throws -> any TerminalScreenModel)?

        package init() {}
    }

    /// Where the control channel and the terminal stream listen. An empty path is one
    /// `LocalSocketPaths` could not name: nothing is bound for it, and a client finds
    /// the section unreachable.
    package let endpoints: LocalEndpoints
    /// The terminals: service, hub, monitor and the stream's `LocalStreamServer`.
    package let stack: GhosttyStack
    /// The store, on the stack's service and job poll.
    package let store: ProjectStore
    /// The servers, made by the first `start`.
    package private(set) var servers: CoreServers?

    private let monitor: any SessionMonitoring
    private let profiles: TerminalProfileKeeper
    private let remoteHost: String
    private let remotePort: Int?
    private let mcpPort: Int?

    /// Builds the stack, the store and the keeper of the terminal profile, and starts
    /// nothing a client could reach but the stream socket, which the stack binds.
    /// Raises the open descriptor limit first, and sweeps the sockets of runs that are
    /// gone.
    package init(overrides: Overrides = Overrides()) {
        // Before anything opens a descriptor in numbers: every live terminal costs
        // several, and a process launched from the Finder may hold only 256.
        let descriptors = DescriptorLimit.raise()
        GhosttyLog.stack.notice("""
            open descriptor limit \(descriptors.before, privacy: .public) -> \(descriptors.after, privacy: .public)
            """)
        var socketFailure: TerminalError?
        let endpoints: LocalEndpoints
        if let given = overrides.endpoints {
            endpoints = given
        } else {
            do {
                endpoints = LocalEndpoints(control: try LocalSocketPaths.control(),
                                           stream: try LocalSocketPaths.server())
            } catch {
                endpoints = LocalEndpoints(control: "", stream: "")
                socketFailure = .localSocketFailed(String(describing: error))
            }
        }
        self.endpoints = endpoints
        remoteHost = overrides.remoteHost
        remotePort = overrides.remotePort
        mcpPort = overrides.mcpPort

        // The models start with the profile the window sent last, until it sends the
        // current one on connect.
        let profileFile = overrides.profileFile ?? TerminalProfileFile()
        let stack: GhosttyStack
        if let make = overrides.makeScreenModel {
            stack = GhosttyStack(localSocketPath: endpoints.stream, startupFailure: socketFailure,
                                 profile: profileFile.read(), makeScreenModel: make)
        } else {
            stack = GhosttyStack(localSocketPath: endpoints.stream, startupFailure: socketFailure,
                                 profile: profileFile.read())
        }
        self.stack = stack
        monitor = overrides.monitor ?? stack.monitor

        // A moved settings directory reads none of the defaults the installed Wietty
        // keeps; a test that hands its own suite reads that suite.
        let store = ProjectStore(defaults: overrides.defaults ?? TestHost.defaults, config: overrides.config,
                                 legacyDefaults: overrides.defaults != nil || !SettingsDirectory.isMoved,
                                 service: stack.service, jobEvents: stack.pollJobs)
        stack.followScrollbackSetting(of: store)
        self.store = store
        profiles = TerminalProfileKeeper(file: profileFile,
                                         apply: { [weak stack] in stack?.profile = $0 },
                                         raise: { [weak store] in store?.notices.raise($0) })
        // Unconditional: the sweep removes only a socket whose owner's pid is gone.
        LocalSocketPaths.sweep()
    }

    /// What `server.stop` does once it has been answered. Read by `start`, so a value set after it is
    /// ignored; while nil the method is refused.
    package var onServerStop: (@MainActor () -> Void)?

    /// Why no terminal can be opened, or nil: the stream socket could not be bound.
    package var setupError: String? { stack.setupError }

    /// The launch, in this order: the periodic refresh, clearing the sessions of the
    /// last launch, the monitor handed the store's `handle`, the control socket,
    /// `whenControlIsUp`, then the MCP host and the remote server. PTYs die with the
    /// process, so every stored session id is dead; they are cleared before the monitor
    /// starts, so no event can arrive for an id about to be wiped.
    ///
    /// A second call makes nothing new: the refresh and the clearing do nothing the
    /// second time, the monitor is handed the same handler again, the control server is
    /// started again only if it was stopped, and `whenControlIsUp` is called again.
    ///
    /// - Parameter whenControlIsUp: called once the control socket has been started,
    ///   before anything here is awaited. Called also when it could not be bound: a
    ///   client then finds the section unreachable.
    package func start(whenControlIsUp: @MainActor () -> Void = {}) async {
        store.startPeriodicRefresh()
        store.clearDeadSessions()
        monitor.start { [store] event in store.handle(event) }
        let servers = self.servers ?? CoreServers(store: store, streamer: stack.hub, remoteHost: remoteHost,
                                                  remotePort: remotePort, mcpPort: mcpPort,
                                                  serverInfo: ServerInfo(build: BuildIdentity.current,
                                                                         setupError: stack.setupError))
        self.servers = servers
        // Before the socket listens, so the window's first profile finds its keeper.
        servers.controlDispatcher.onTerminalProfile = { [profiles] in profiles.set($0, as: $1) }
        servers.controlDispatcher.onServerStop = onServerStop
        // An empty path is refused before anything is bound, and leaves the server nil.
        servers.startControl(path: endpoints.control)
        whenControlIsUp()
        // Does nothing the second time.
        await servers.start()
    }

    /// Stops the control channel, closes every terminal and stops the stream server,
    /// which unlinks both sockets. Synchronous, because the quit runs it from a
    /// notification. The MCP host and the remote server end with the process.
    /// A `start` after `stop` is not supported: the stream server stays stopped.
    package func stop() {
        servers?.stopControl()
        stack.shutDown()
    }
}
