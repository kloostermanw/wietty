import Foundation
import WiettyCore

/// Composition of the core: the store, its servers, the order they start in, and the
/// teardown that closes the terminals at quit.
///
/// The one file of the frontend that names `ProjectStore` (`FrontendBoundaryTests` holds
/// that). It makes the store, introduces its scrollback setting to the terminal stack,
/// and in `start` runs what the core needs at launch. Every view reads the store's data
/// over the local control channel instead, as a client of this Mac's own core.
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
/// is making the store, deciding to run it, the order the window depends on, and the quit
/// teardown, which needs AppKit.
@MainActor
@Observable
final class ServerRuntime {
    /// The core's store. Nothing outside this type reaches it.
    @ObservationIgnored private let store: ProjectStore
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
    /// Where the profile `terminal.set_profile` brings is saved.
    @ObservationIgnored private let profileFile: TerminalProfileFile
    /// Applies and saves the profile `terminal.set_profile` brings. Made by `start`.
    /// Here for this step only: the core takes it over when it makes its own stack.
    @ObservationIgnored private var profileKeeper: TerminalProfileKeeper?

    /// The launch's runtime: makes the store on the stack's terminal service and job poll,
    /// and introduces the store's scrollback setting to the stack. Made while the app
    /// builds its object graph, so before any terminal can be opened.
    convenience init(terminals: TerminalStack) {
        // The job poll needs the live service, which only exists once the stack is
        // built, so the store is handed a closure rather than the service itself.
        let store = ProjectStore(service: terminals.service, jobEvents: terminals.ghostty.pollJobs)
        terminals.ghostty.followScrollbackSetting(of: store)
        self.init(store: store)
    }

    /// - Parameters:
    ///   - store: the core's store. Only a test hands one in; the launch's is made by
    ///     `init(terminals:)`.
    ///   - controlPath, remoteHost, remotePort, mcpPort: what `CoreServers` is made with
    ///     in place of the launch's values. Only a test passes them.
    ///   - profileFile: where the terminal profile is saved. Only a test passes one.
    init(store: ProjectStore, controlPath: String? = nil, remoteHost: String = "0.0.0.0",
         remotePort: Int? = nil, mcpPort: Int? = nil, profileFile: TerminalProfileFile = TerminalProfileFile()) {
        self.store = store
        self.controlPath = controlPath
        self.remoteHost = remoteHost
        remotePortOverride = remotePort
        mcpPortOverride = mcpPort
        self.profileFile = profileFile
    }

    /// Brings up everything that should be running at launch: the core's own steps
    /// (`startCore`), then the servers. A second call makes nothing new: the refresh
    /// and the sweep are no ops the second time, the monitor is handed the same
    /// handler again, the control server is started again only if it was stopped, and
    /// `whenControlIsUp` is called again, as every call always has.
    ///
    /// The window runs its own steps (the memory monitor, the setup error, its wiring)
    /// before calling this, so that none of them comes after the monitor has started.
    ///
    /// - Parameter whenControlIsUp: called once the control channel's local server has
    ///   been started, before anything here is awaited. The window starts its local
    ///   section's store in it, so that store finds a socket that listens and does not
    ///   wait for the other servers. Called also when the socket could not be bound:
    ///   the store then says so, as an unreachable section.
    func start(terminals: TerminalStack, whenControlIsUp: @MainActor () -> Void = {}) async {
        startCore(monitor: terminals.monitor)
        let servers = self.servers ?? CoreServers(store: store, streamer: terminals.streamer,
                                                  remoteHost: remoteHost, remotePort: remotePortOverride,
                                                  mcpPort: mcpPortOverride)
        self.servers = servers
        // Before the socket listens, so the window's first profile finds its keeper.
        let keeper = profileKeeper ?? TerminalProfileKeeper(
            file: profileFile,
            apply: { [weak stack = terminals.ghostty] in stack?.profile = $0 },
            raise: { [store] in store.notices.raise($0) })
        profileKeeper = keeper
        servers.controlDispatcher.onTerminalProfile = { [keeper] in keeper.set($0, as: $1) }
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

    /// The core's steps of the launch, in this order: the periodic refresh, clearing the
    /// sessions of the last launch, then the monitor, handed the store's `handle`. PTYs
    /// die with the app, so every stored session id is dead; they are cleared before the
    /// monitor starts, so no event can arrive for an id that is about to be wiped.
    ///
    /// Apart from `start` so a test can hand it a monitor that records the order.
    func startCore(monitor: any SessionMonitoring) {
        store.startPeriodicRefresh()
        store.clearDeadSessions()
        monitor.start { [store] event in store.handle(event) }
    }
}
