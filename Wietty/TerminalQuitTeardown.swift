import AppKit
import Foundation

/// Closes the window's panes when the app quits, because nothing else will.
///
/// The terminals are not closed and the server is not stopped: they are the server's
/// (`wietty-server`, a process of its own), and they outlive the window, which a next
/// launch finds again. What is the window's is its panes: each close stops the pane's
/// link and bridge (the helper exits as its socket closes) and destroys its surface.
/// An object still alive at exit gets no `deinit`, so without this every pane's bridge
/// socket would be left in the temp directory until a server's `LocalSocketPaths.sweep`
/// found its owner gone. Synchronous delivery is required, hence `queue: nil`: an
/// `OperationQueue` hop may not run before the process is gone.
///
/// A type of its own, owned by `ServerRuntime`. `NSApplication` is AppKit, which the
/// core never imports, and the owner has to be something with a `deinit`, which
/// `TerminalStack` is not: it is a struct, so the token would have nowhere to be
/// handed back from.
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
    ///   weakly, so an observer that outlives this cannot resurrect them. Closed while
    ///   the surface host is certain to be whole: each close stops its link and
    ///   bridge (the helper exits as its socket closes) and destroys its surface. Nil
    ///   for a window with no panes (libghostty or the helper failed).
    init(panes: TerminalPanes?) {
        token = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak panes] _ in
            MainActor.assumeIsolated {
                Self.run(closePanes: { panes?.closeAll() })
            }
        }
    }

    /// What quitting does: the panes are closed, and nothing else. A function of its
    /// own so it is tested without posting `willTerminate`.
    static func run(closePanes: () -> Void) {
        closePanes()
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}
