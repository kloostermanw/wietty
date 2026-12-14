import Foundation
import WiettyCore

/// The frontend's one hold on the core. What it calls of the core is make
/// (`CoreRuntime.init`), start and stop, and what it is handed back is the two socket
/// paths (`endpoints`) and the stream socket's failure (`setupError`). Everything else of
/// the core, the store, the terminals and the servers, `CoreRuntime` builds and starts
/// by itself, and every view reads the core's data over the local control channel, as a
/// client of this Mac's own core.
///
/// The one file of the frontend that names a core type in code (`FrontendBoundaryTests`
/// holds that).
///
/// Owned by `WiettyApp` rather than by `ContentView`. It is here for what comes next:
/// phase 5 has the app find a core process that is already running, start one if there
/// is none, attach, and offer an explicit stop (issue #84). A view cannot be the thing
/// that adopts a process it did not start, and a core whose lifetime is a view's quietly
/// becomes one again the moment a second scene exists.
///
/// What stays here is the quit teardown, which needs AppKit: it closes the window's
/// panes, then stops the core.
@MainActor
@Observable
final class ServerRuntime {
    /// The core. Nothing outside this type reaches it.
    @ObservationIgnored private let core: CoreRuntime
    /// Closes the panes and stops the core when the app quits. Made by the first
    /// `start`, and held here so it lives as long as the app does. Read only, for tests.
    @ObservationIgnored private(set) var quitTeardown: TerminalQuitTeardown?

    /// The launch's runtime: the core with none of a test's overrides. Made while the
    /// app builds its object graph, so before any terminal can be opened.
    convenience init() {
        self.init(core: CoreRuntime())
    }

    /// - Parameter core: the core to hold. Only a test hands one in, made with its own
    ///   sockets, ports and files; the launch's is made by `init()`.
    init(core: CoreRuntime) {
        self.core = core
    }

    /// Where the core's control channel and terminal stream listen.
    var endpoints: LocalEndpoints { core.endpoints }

    /// The core's own startup failure (its stream socket could not be bound), or nil.
    /// Handed to `TerminalStack`, which says it after the window's own failures
    /// (libghostty, the helper).
    var setupError: String? { core.setupError }

    /// Starts the core (`CoreRuntime.start`) and makes the quit teardown, once. A
    /// second call makes nothing new in the core and calls `whenControlIsUp` again.
    ///
    /// The window runs its own steps (the memory monitor, the setup error, its wiring)
    /// before calling this, so that none of them comes after the core's monitor has
    /// started.
    ///
    /// - Parameter panes: the window's panes, closed at quit before the core stops.
    ///   Nil when the window has none (libghostty or the helper failed).
    /// - Parameter whenControlIsUp: called once the core's control socket has been
    ///   started, before anything here is awaited. The window starts its local
    ///   section's store in it, so that store finds a socket that listens and does not
    ///   wait for the other servers. Called also when the socket could not be bound:
    ///   the store then says so, as an unreachable section.
    func start(panes: TerminalPanes?, whenControlIsUp: @MainActor () -> Void = {}) async {
        if quitTeardown == nil {
            quitTeardown = TerminalQuitTeardown(panes: panes, stopCore: { [weak core] in core?.stop() })
        }
        await core.start(whenControlIsUp: whenControlIsUp)
    }
}
