import Foundation
import WiettyCore

/// The frontend's one hold on the core. What it calls of the core is make
/// (`CoreRuntime.init`), start and stop, and what it is handed back is the two socket
/// paths (`endpoints`). Everything else of the core, the store, the terminals and the
/// servers, `CoreRuntime` builds and starts by itself, and every view reads the core's
/// data over the local control channel, as a client of this Mac's own core. That
/// includes the core's setup error, which is the local store's
/// `settings.server.setupError`.
///
/// One core serves a settings directory, and it holds that directory's lock. When
/// another app's core holds it, making the core throws `ServerLockError.held`, this app
/// hosts none (`hostsCore` is false), and it is a window on that core through the
/// directory's fixed sockets, the same `endpoints` that core listens on. Any other
/// failure to make the core is the window's own sentence (`failure`).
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
/// panes, then stops the core when this app hosts it, and nothing else.
@MainActor
@Observable
final class ServerRuntime {
    /// The core, when this app hosts it. Nil when another app's core serves the
    /// settings directory (its lock is held): this app is then a window on that one.
    @ObservationIgnored private let core: CoreRuntime?
    /// Where the directory's server listens, whoever it is.
    let endpoints: LocalEndpoints
    /// Why no server could be started, for the window's own alert, or nil.
    let failure: String?
    /// Closes the panes and stops the core when the app quits. Made by the first
    /// `start`, and held here so it lives as long as the app does. Read only, for tests.
    @ObservationIgnored private(set) var quitTeardown: TerminalQuitTeardown?

    /// Whether this app hosts the core, rather than being a window on another app's.
    var hostsCore: Bool { core != nil }

    /// The launch's runtime: the core with none of a test's overrides, or a window on
    /// the core that holds the settings directory's lock. Made while the app builds its
    /// object graph, so before any terminal can be opened. Never throws.
    ///
    /// The endpoints are named from `SettingsDirectory.url` and the temporary directory,
    /// as the core names its own (`CoreRuntime.defaultEndpoints(in:)`), so a window finds
    /// the other app's core where it listens.
    convenience init() {
        self.init(make: { try CoreRuntime() },
                  endpoints: CoreRuntime.defaultEndpoints(in: SettingsDirectory.url))
    }

    /// - Parameter make: makes the core. A held lock (`ServerLockError.held`) is no
    ///   failure: another app's core serves the directory. Anything else it throws is
    ///   `failure`.
    /// - Parameter endpoints: where that other core listens, used when no core is made.
    init(make: () throws -> CoreRuntime, endpoints: LocalEndpoints) {
        var made: CoreRuntime?
        var sentence: String?
        do {
            made = try make()
        } catch ServerLockError.held {
            // Another Wietty serves this directory. Its sockets are these endpoints.
        } catch {
            sentence = "Could not start the server: \(error)"
        }
        core = made
        self.endpoints = made?.endpoints ?? endpoints
        failure = sentence
    }

    /// - Parameter core: the core to hold. Only a test hands one in, made with its own
    ///   sockets, ports and files; the launch's is made by `init()`.
    convenience init(core: CoreRuntime) {
        self.init(make: { core }, endpoints: core.endpoints)
    }

    /// What the quit teardown runs after the panes: stops the core when this app hosts
    /// it, and does nothing otherwise (a window stops, unlinks and sweeps nothing it
    /// does not own). Holds the core weakly. Read by `start` and by tests.
    var stopCore: @MainActor () -> Void {
        { [weak core] in core?.stop() }
    }

    /// Makes the quit teardown, once, then starts the core (`CoreRuntime.start`) when
    /// this app hosts it, or else calls `whenControlIsUp` at once: another app's core is
    /// already listening, or nothing is, and the store then says so. A second call
    /// makes nothing new in the core and calls `whenControlIsUp` again.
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
            quitTeardown = TerminalQuitTeardown(panes: panes, stopCore: stopCore)
        }
        if let core {
            await core.start(whenControlIsUp: whenControlIsUp)
        } else {
            whenControlIsUp()
        }
    }
}
