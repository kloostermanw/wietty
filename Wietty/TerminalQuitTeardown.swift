import AppKit
import Foundation

/// Tears every terminal down when the app quits, because nothing else will: the
/// window's panes first, then the core (`CoreRuntime.stop`, through `ServerRuntime`),
/// which stops the control channel, closes every terminal and stops the stream server,
/// unlinking both sockets. A window on another app's core stops nothing: its
/// `stopCore` does nothing.
///
/// A PTY the app spawned cannot outlive it usefully, and an object still alive at
/// exit gets no `deinit`, so without this every pane's bridge socket and the core's
/// sockets would be left in the temp directory until the next launch's
/// `LocalSocketPaths.sweep` found their owner gone, and the shell would only die
/// because its master happened to close. Synchronous delivery is required, hence
/// `queue: nil`: an `OperationQueue` hop may not run before the process is gone.
///
/// A type of its own, owned by `ServerRuntime`, rather than a few lines inside the
/// core. Two reasons. `NSApplication` is AppKit, and the core never imports it. And
/// the owner has to be something with a `deinit`, which `TerminalStack` is not: it is
/// a struct, so the token would have nowhere to be handed back from.
@MainActor
final class TerminalQuitTeardown {
    /// Held only so it can be removed: an observer left registered after this is
    /// gone is a token `NotificationCenter` keeps forever. `nonisolated(unsafe)`
    /// because a nonisolated `deinit` on a main actor type may only touch immutable
    /// state, and the token is an opaque `NSObjectProtocol` carrying no `Sendable`
    /// conformance; the only access from outside the main actor is the `deinit` that
    /// hands it straight back.
    private nonisolated(unsafe) let token: NSObjectProtocol

    /// - Parameter panes: every pane, of this Mac's terminals and of other Macs', held
    ///   weakly, so an observer that outlives this cannot resurrect them. Closed first,
    ///   while the surface host is certain to be whole: each close stops its link and
    ///   bridge (the helper exits as its socket closes) and destroys its surface. Nil
    ///   for a window with no panes (libghostty or the helper failed).
    /// - Parameter stopCore: stops the core, which unlinks both of its sockets. It must
    ///   not hold the core strongly.
    init(panes: TerminalPanes?, stopCore: @escaping @MainActor () -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak panes] _ in
            MainActor.assumeIsolated {
                Self.run(closePanes: { panes?.closeAll() }, stopCore: stopCore)
            }
        }
    }

    /// What quitting does, in this order: the panes are closed, then the core is
    /// stopped, so every pane's surface is destroyed and its link ended before the
    /// terminals it shows are closed. A function of its own so the order is tested
    /// without posting `willTerminate`.
    static func run(closePanes: () -> Void, stopCore: () -> Void) {
        closePanes()
        stopCore()
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}
