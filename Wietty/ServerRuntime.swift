import Darwin
import Foundation
import OSLog
import WiettyCore

/// The frontend's hold on this Mac's server: where it listens (`endpoints`), and the
/// finding or launching of it. The server is `wietty-server`, a process of its own
/// that serves one settings directory; every view reads its data over the local
/// control channel and every pane of this Mac reaches a terminal over its stream
/// socket. The window names no core object: it imports `WiettyCore` for values and
/// helpers that start nothing (`LocalEndpoints`, `LocalSocketPaths`,
/// `SettingsDirectory`, `TestHost`, `ServerExit`).
///
/// **Find or launch.** `start` probes the control socket with a real connect
/// (`connects`). When nothing answers it launches the server (`ServerLauncher`) and
/// probes every 50 ms, at most 100 times (5 s), until it answers. A child that exits
/// 75 lost the race for the directory's lock to another server, launched by another
/// window at the same moment, and the wait goes on for that one. When 10 more probes
/// (500 ms) find nobody after such an exit, the holder went without listening (most
/// often a server on its way out, as after Restart Server), and the server is launched
/// again, within the same 100 probes. A child that exits with anything else ends the
/// wait at once. A server that did not come up is the
/// window's own sentence (`failure`, "Could not start the server."), and the local
/// section then says it is unreachable. A server that answers later, once the local
/// store connects, clears it (`serverAnswered`).
///
/// **The quit.** The server is left running: its terminals are its own and outlive
/// the window. What the quit does is the window's: `TerminalQuitTeardown` closes the
/// panes.
///
/// **A test host** launches nothing and probes nothing: its window shows an
/// unreachable local section. A test that needs a core makes one in the test process
/// (`TestCore`).
///
/// Owned by `WiettyApp` rather than by `ContentView`: what runs is the app's
/// business, and a view's lifetime is not.
@MainActor
@Observable
final class ServerRuntime {
    /// How long the wait sleeps between two probes.
    static let probeInterval: Duration = .milliseconds(50)
    /// How many probes the wait makes before it gives up: 5 s.
    static let probeLimit = 100
    /// How many probes after a child's exit 75 (the lock was held) find nobody before
    /// the server is launched again: 500 ms.
    static let relaunchAfter = 10
    /// The window's sentence for a server that did not come up.
    static let launchFailure = "Could not start the server."
    /// Why a launch failed, for whoever reads the log: the window's sentence says no more.
    private static let log = Logger(subsystem: "eu.kloosterman.wietty", category: "server")

    /// Where the settings directory's server listens.
    let endpoints: LocalEndpoints
    /// Why no server was reached, for the window's own alert, or nil. Set by `start`.
    private(set) var failure: String?
    /// A stop or a restart of the server is under way (`ServerControl`), or the wait of
    /// `start` for the server it found or launched. A stop or a restart does nothing
    /// meanwhile, and Quit and Stop Server is drawn disabled.
    private(set) var isControlling = false
    /// Closes the panes when the app quits. Made by the first `start`, and held here
    /// so it lives as long as the app does. Read only, for tests.
    @ObservationIgnored private(set) var quitTeardown: TerminalQuitTeardown?

    @ObservationIgnored private let launcher: any ServerLaunching
    /// Why the local section offers Start Server, or nil. Set when a launch failed at
    /// the start and by `ServerControl` for a server that was stopped or died again;
    /// cleared when a server answers (`serverAnswered`).
    private(set) var startOffer: ServerLoss.Reason?
    /// When this window last launched a server for one that died (`ServerLoss.step`).
    @ObservationIgnored private(set) var lastRelaunch: Date?
    @ObservationIgnored private let probe: @MainActor (String) -> Bool
    @ObservationIgnored private let presenceProbe: @MainActor (String) -> ServerPresence
    @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void
    @ObservationIgnored private let testHost: Bool

    /// - Parameters:
    ///   - endpoints: the server's sockets, named from `SettingsDirectory.url` and the
    ///     temporary directory, as the server names its own.
    ///   - launcher: starts the server when none answers.
    ///   - probe: whether something accepts a connection on the control socket.
    ///   - presence: what a connect to the control socket says of the server.
    ///   - sleep: the wait between two probes.
    ///   - testHost: true launches nothing and probes nothing.
    init(endpoints: LocalEndpoints = LocalSocketPaths.fixed(in: SettingsDirectory.url),
         launcher: any ServerLaunching = ServerLauncher(),
         probe: @escaping @MainActor (String) -> Bool = ServerRuntime.connects,
         presence: @escaping @MainActor (String) -> ServerPresence = ServerRuntime.presence(at:),
         sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         testHost: Bool = TestHost.isActive) {
        self.endpoints = endpoints
        self.launcher = launcher
        self.probe = probe
        self.presenceProbe = presence
        self.sleep = sleep
        self.testHost = testHost
    }

    /// Whether a server answers on the control socket now. An empty path (one that
    /// could not be named) never does, and is not probed.
    func isUp() -> Bool { !endpoints.control.isEmpty && probe(endpoints.control) }

    /// Whether this window acts on a lost server at all: not under a test host.
    var reacts: Bool { !testHost }

    /// What a connect to the control socket says now. A path that could not be named
    /// has no server.
    func presence() -> ServerPresence {
        endpoints.control.isEmpty ? .stopped : presenceProbe(endpoints.control)
    }

    func offerStart(_ reason: ServerLoss.Reason) { startOffer = reason }
    func noteRelaunch(at date: Date) { lastRelaunch = date }

    static func presence(at path: String) -> ServerPresence {
        switch LocalControlLink.connect(at: path) {
        case .success(let fd):
            close(fd)
            return .up
        case .failure(let error):
            return error.code == .ENOENT ? .stopped : .died
        }
    }

    /// Finds the server or launches it and waits for its socket. False, with `failure`
    /// set, when none came up; true, with `failure` nil, when one answers.
    @discardableResult
    func findOrLaunch() async -> Bool {
        failure = nil
        if isUp() { return true }
        guard var child = launch() else {
            failure = Self.launchFailure
            return false
        }
        var idleSinceLockHeld = 0
        var ended = false
        for probe in 1...Self.probeLimit {
            await sleep(Self.probeInterval)
            if isUp() { return true }
            guard let code = child.code else { continue }
            // Any exit but a held lock ends the wait.
            guard code == ServerExit.lockHeld else {
                Self.log.error("the server exited \(code, privacy: .public) before it listened")
                ended = true
                break
            }
            // A child that lost the lock leaves the wait to the server that has it, for
            // `relaunchAfter` probes; one that never listens has gone (or was going), so
            // the server is launched again, unless no probe is left to wait for it.
            idleSinceLockHeld += 1
            guard idleSinceLockHeld >= Self.relaunchAfter, probe < Self.probeLimit else { continue }
            guard let next = launch() else {
                ended = true
                break
            }
            child = next
            idleSinceLockHeld = 0
        }
        if !ended {
            Self.log.error("no server answered within \(Self.probeLimit, privacy: .public) probes")
        }
        failure = Self.launchFailure
        return false
    }

    /// Launches the server, or nil when it could not be.
    private func launch() -> ChildStatus? {
        let child = ChildStatus()
        do {
            try launcher.launch(exited: { child.code = $0 })
        } catch ServerLaunchError.missingExecutable {
            Self.log.error("the server could not be launched: wietty-server is missing or not executable")
            return nil
        } catch ServerLaunchError.spawnFailed(let code) {
            let reason = String(cString: strerror(code))
            Self.log.error("the server could not be launched: \(reason, privacy: .public) (\(code, privacy: .public))")
            return nil
        } catch {
            Self.log.error("the server could not be launched: \(String(describing: error), privacy: .public)")
            return nil
        }
        return child
    }

    /// Marks a stop or a restart as under way: false, changing nothing, when one is
    /// already. Each true is ended by `endControlling`.
    func beginControlling() -> Bool {
        guard !isControlling else { return false }
        isControlling = true
        return true
    }

    func endControlling() {
        isControlling = false
    }

    /// The local section's store reached its connected state: a server answers after
    /// all, also one that came up after the wait gave up, so a stored `failure` goes.
    /// What the window shows is its own (`WindowNotice`): an alert still up stays.
    func serverAnswered() {
        failure = nil
        startOffer = nil
    }

    /// Makes the quit teardown, once, then finds or launches the server (nothing under
    /// a test host), then calls `whenControlIsUp`, also when no server came up: the
    /// local section's store is started in it, and says so as an unreachable section.
    /// A second call makes no second teardown. While it finds or launches, it counts as
    /// a control under way (`isControlling`), so Quit and Stop Server waits for it.
    ///
    /// - Parameter panes: the window's panes, closed at quit. Nil when the window has
    ///   none (libghostty or the helper failed).
    func start(panes: TerminalPanes?, whenControlIsUp: @MainActor () -> Void = {}) async {
        if quitTeardown == nil { quitTeardown = TerminalQuitTeardown(panes: panes) }
        if !testHost {
            // The wait counts as a control under way: Quit and Stop Server pressed now
            // would find no server yet, quit, and leave the one coming up with no window.
            // Ended only by the call that began it.
            let owns = beginControlling()
            if !(await findOrLaunch()) { startOffer = .notStarted }
            if owns { endControlling() }
        }
        whenControlIsUp()
    }

    /// Whether something accepts a connection on the Unix socket at `path`: a real
    /// connect, closed at once. A server that holds the lock but does not listen yet,
    /// and a socket file a dead server left (the connect is refused), are not up.
    static func connects(_ path: String) -> Bool {
        guard let fd = LocalControlLink.connectedSocket(at: path) else { return false }
        close(fd)
        return true
    }

    /// The exit status of the child a wait launched, once it has been reaped.
    @MainActor private final class ChildStatus {
        var code: Int32?
    }
}
