import Foundation
import WiettyCore
import WiettyShared

/// The terminal this launch runs on, built once.
///
/// There is one terminal: a PTY Wietty spawns and owns, read into a screen model by
/// the core, and shown by a libghostty surface in the main window while its pane
/// shows it. This type is what builds it, and it stays a layer of its own rather than
/// being folded into `GhosttyStack`, because building the surface host is a step that
/// can fail and the failure has to become something the app can show rather than
/// something a call site has to handle.
///
/// Everything downstream is handed the three protocol shaped pieces and never asks
/// what is behind them. `ghostty` is the exception, for the parts only this terminal
/// serves, and `panes`, which owns every surface.
@MainActor
struct TerminalStack {
    let service: any TerminalService
    let streamer: any ScreenStreaming
    let monitor: any SessionMonitoring
    let ghostty: GhosttyStack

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
    /// and the local socket together. `TerminalQuitTeardown` closes them at quit, before
    /// the stack's own terminals, so no pane's surface outlives the teardown.
    let panes: TerminalPanes?

    /// What is wrong with the terminal, if anything. With nothing left to fall back
    /// to, this message is all a user whose libghostty failed to start ever gets,
    /// so it has to say what they can do about it.
    var setupError: String? { ghostty.setupError }

    /// - Parameter ghosttyHost: injected so tests can build this with no framework
    ///   and no Metal device. Nil on the real launch, where the real
    ///   `GhosttySurfaceHost` is created here and its failure becomes `setupError`.
    /// - Parameter helperPath: where the bundled `wietty-pty` is, defaulting to the
    ///   real lookup. The panes' surfaces run it, so the app checks it here: nil, or a
    ///   file that is not executable, is a startup error. Injected for the same reason
    ///   the host is: with a working host and a real bundle nothing here can produce a
    ///   `setupError`, so a test of how this type carries one would have nothing to
    ///   carry.
    /// - Parameter localSocketPath: where the stack's `LocalStreamServer` listens.
    ///   Nil on the real launch: `LocalSocketPaths.server()`, a path that names this
    ///   process. Tests pass a path of their own, since they build several stacks in
    ///   the app's one process.
    /// - Parameter remoteConnections: the connections a pane of another Mac reads its
    ///   connection from at every attempt. Nil: no pane of another Mac can be made.
    /// - Parameter savedProfile: what the terminals' models start with: the profile the
    ///   server saved when the window last sent one (`TerminalProfileFile`). A test
    ///   passes its own, since the sandbox's file is the test host's.
    /// - Parameter makeScreenModel: builds each terminal's model; the real one unless a
    ///   test needs an open that fails (`GhosttyStack.init`).
    init(ghosttyHost: (any GhosttyConfiguring)? = nil,
         helperPath: String? = Self.helperPath(),
         localSocketPath: String? = nil,
         remoteConnections: RemoteConnectionsStore? = nil,
         savedProfile: TerminalProfile = TerminalProfileFile().read(),
         makeScreenModel: @escaping @MainActor (TerminalSize, _ scrollbackLines: Int, TerminalProfile,
                                                TerminalModelEffects) throws -> any TerminalScreenModel
             = { try GhosttyVtScreenModel(size: $0, scrollbackLines: $1, profile: $2, effects: $3) }) {
        let helper = helperPath.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        var socketFailure: TerminalError?
        let serverPath: String
        if let localSocketPath {
            serverPath = localSocketPath
        } else {
            do {
                serverPath = try LocalSocketPaths.server()
            } catch {
                serverPath = ""
                socketFailure = .localSocketFailed(String(describing: error))
            }
        }
        // A host that could not be built still yields a stack, so the app launches
        // and can explain itself rather than failing at every call site.
        let built = Self.buildHost(injected: ghosttyHost)
        // The failure REASON is passed in, not patched on afterwards, so the stack
        // installs a service that throws the same error `setupError` shows. Ordered
        // deliberately: a libghostty that will not start is the more fundamental
        // failure, and a build with that problem usually has the helper problem
        // too, so reporting the helper first would bury the real cause; the socket
        // comes last, since without a helper no surface would reach it anyway.
        let failure = built.error ?? (helper == nil ? .ghosttyHelperMissing : socketFailure)
        // What the model answers with and which notifications it reports come from
        // the ghostty configuration, which the window reads and sends over the local
        // control channel (`TerminalProfileSender`) on connect and after every change.
        // Until it arrives the models answer with what the server saved last.
        let stack = GhosttyStack(localSocketPath: serverPath,
                                 startupFailure: failure,
                                 profile: savedProfile,
                                 makeScreenModel: makeScreenModel)
        ghostty = stack
        service = stack.service
        streamer = stack.hub
        monitor = stack.monitor
        desktopNotifications = DesktopNotificationSetting(host: built.host)
        ghosttyColors = GhosttyColorSettings(host: built.host)
        configuration = built.host
        if let host = built.host as? GhosttySurfaceHost, let helper {
            let panes = TerminalPanes(host: host, helperPath: helper, serverPath: serverPath,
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
        // Unconditional, because the sweep answers "is this socket abandoned" itself
        // (its owner's pid is gone) rather than trusting its caller to be the only
        // Wietty on the machine.
        LocalSocketPaths.sweep()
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
    /// The failure is a `TerminalError`, not a `String`, so the stack can install a
    /// service that throws the SAME error the user is shown. A string would only
    /// reach `setupError`, leaving every terminal action to throw whatever the
    /// stack's own guard branch chose.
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
