import Foundation
import WiettyCore
import WiettyShared

/// The window's half of the terminals, built once: the libghostty surface host, the
/// panes that show terminals in it, the bundled helper each surface runs, and the two
/// settings kept in `ghostty.cfg` (desktop notifications and the colours).
///
/// The other half, each terminal's PTY, its screen model and the stream the panes read
/// it from, is the core's (`ServerRuntime` makes and starts it, or another app's core
/// serves it). This type is handed only the stream socket's path, which the panes
/// connect to, and a way to read the server's setup error.
///
/// It stays a layer of its own because building the surface host is a step that can
/// fail, and the failure has to become something the window can show (`setupError`)
/// rather than something a call site has to handle. A window whose host or helper
/// failed has no panes, and the core's terminals run all the same: the iPad and the
/// browser still show them.
@MainActor
struct TerminalStack {
    /// The Settings window's control over libghostty's `desktop-notifications`.
    ///
    /// Built here because the composition root is where the setting and the host it
    /// drives are introduced to each other.
    let desktopNotifications: DesktopNotificationSetting

    /// The Settings window's control over the terminal's colours, built here for the
    /// same reason `desktopNotifications` is.
    let ghosttyColors: GhosttyColorSettings

    /// The ghostty configuration: the real host on a launch, an inert one when
    /// libghostty would not start, a test's fake. Its profile reaches the terminals'
    /// models over the local control channel only (`TerminalProfileSender`).
    let configuration: any GhosttyConfiguring

    /// Told the id of every surface the user typed a key in. A stack with no real host
    /// (a test's) has no surface to type in, so nothing is set.
    func onUserTyped(_ handler: (@MainActor (String) -> Void)?) {
        (configuration as? GhosttySurfaceHost)?.onUserTyped = handler
    }

    /// The panes, of this Mac's terminals and of other Macs', nil when there is no real
    /// surface host or no helper (a stack that failed to build, or one a test built on
    /// a fake host). Every terminal the main window's pane shows is shown through it,
    /// and every surface is one of its panes'. Without a connection store it shows this
    /// Mac's terminals only.
    ///
    /// Built here because this is the one place that has the concrete host, the helper
    /// and the stream socket's path together. `TerminalQuitTeardown` closes them at
    /// quit, before the core closes its terminals, so no pane's surface outlives the
    /// teardown.
    let panes: TerminalPanes?

    /// Why no terminal can be shown or opened, or nil: libghostty's failure, else the
    /// missing helper, else what the server reports of itself (read each time, since
    /// it arrives over the control channel after the window has connected). With
    /// nothing left to fall back to, this message is all a user whose libghostty failed
    /// to start ever gets, so it has to say what they can do about it. The window shows
    /// it at launch (and the server's when it arrives) and the pane in place of a
    /// terminal.
    @MainActor var setupError: String? { ownSetupError ?? coreSetupError() }

    /// The window's own failure: libghostty, else the helper.
    private let ownSetupError: String?
    /// What the server reports of itself (`settings.server.setupError` of the local
    /// store in the app): its stream socket could not be made or bound.
    private let coreSetupError: @MainActor () -> String?

    /// - Parameter ghosttyHost: injected so tests can build this with no framework
    ///   and no Metal device. Nil on the real launch, where the real
    ///   `GhosttySurfaceHost` is created here and its failure becomes `setupError`.
    /// - Parameter helperPath: where the bundled `wietty-pty` is, defaulting to the
    ///   real lookup. The panes' surfaces run it, so the app checks it here: nil, or a
    ///   file that is not executable, is a startup error. Injected for the same reason
    ///   the host is: with a working host and a real bundle nothing here can produce a
    ///   `setupError`, so a test of how this type carries one would have nothing to
    ///   carry.
    /// - Parameter streamPath: where the core's terminal stream listens
    ///   (`ServerRuntime.endpoints`), which every pane of this Mac's terminals
    ///   connects to.
    /// - Parameter coreSetupError: the server's own startup failure, read each time
    ///   `setupError` is and said after the window's own. The app reads it from the
    ///   local store's `settings`, since the server may be another app's.
    /// - Parameter remoteConnections: the connections a pane of another Mac reads its
    ///   connection from at every attempt. Nil: no pane of another Mac can be made.
    init(ghosttyHost: (any GhosttyConfiguring)? = nil,
         helperPath: String? = Self.helperPath(),
         streamPath: String,
         coreSetupError: @escaping @MainActor () -> String?,
         remoteConnections: RemoteConnectionsStore? = nil) {
        let helper = helperPath.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        // A host that could not be built still yields a stack, so the app launches
        // and can explain itself rather than failing at every call site.
        let built = Self.buildHost(injected: ghosttyHost)
        // Ordered deliberately: a libghostty that will not start is the more
        // fundamental failure, and a build with that problem usually has the helper
        // problem too, so reporting the helper first would bury the real cause; the
        // core's socket comes last, since without a helper no surface would reach it
        // anyway.
        let failure = built.error ?? (helper == nil ? .ghosttyHelperMissing : nil)
        ownSetupError = failure?.errorDescription
        self.coreSetupError = coreSetupError
        desktopNotifications = DesktopNotificationSetting(host: built.host)
        ghosttyColors = GhosttyColorSettings(host: built.host)
        configuration = built.host
        if let host = built.host as? GhosttySurfaceHost, let helper {
            let panes = TerminalPanes(host: host, helperPath: helper, serverPath: streamPath,
                                      connections: remoteConnections)
            // Every surface's close request, with whether its helper was alive. Every
            // surface is a pane's, so the panes decide what each means.
            host.onSurfaceCloseRequested = { [weak panes] id, processAlive in
                panes?.closeRequested(surface: id, processAlive: processAlive)
            }
            self.panes = panes
        } else {
            panes = nil
        }
    }

    /// Where the bundled helper is. Nil means it is not in the bundle, which
    /// `init` turns into an actionable startup error.
    static func helperPath() -> String? {
        Bundle.main.url(forAuxiliaryExecutable: "wietty-pty")?.path
    }

    /// The surface host, and the reason it could not be created.
    ///
    /// Returns a configuration either way: on failure `InertGhosttyConfiguration`,
    /// and the error carries the reason. An injected one is used as given, which is
    /// how tests build this with no framework.
    ///
    /// The failure is a `TerminalError`, whose description is the sentence the
    /// window shows (`setupError`), the same one it has always been.
    private static func buildHost(injected: (any GhosttyConfiguring)?)
        -> (host: any GhosttyConfiguring, error: TerminalError?) {
        if let injected { return (injected, nil) }
        do {
            return (try GhosttySurfaceHost(), nil)
        } catch let error as SurfaceHostError {
            // `.initFailed` carries a message written for a user; anything else
            // falls back to its own description rather than to a placeholder, which
            // would throw away the one clue there is about what happened.
            let detail: String
            if case let .initFailed(message) = error {
                detail = message
            } else {
                detail = error.localizedDescription
            }
            return (InertGhosttyConfiguration(), .ghosttyInitFailed(detail))
        } catch {
            return (InertGhosttyConfiguration(), .ghosttyInitFailed(error.localizedDescription))
        }
    }
}
