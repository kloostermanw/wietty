import AppKit
import Foundation
import WiettyCore
import WiettyShared
@testable import Wietty

/// The surface host with no libghostty behind it: what a pane makes its surfaces on
/// (`PaneSurfaceHosting`) and what Settings and the stack read the configuration from
/// (`GhosttyConfiguring`).
///
/// Every test of the panes, of `TerminalStack` and of Settings runs against this.
/// That is the point of the two protocols: the logic is testable with no window and
/// no Metal device, and only rendering needs a real host.
@MainActor
final class FakeSurfaceHost: PaneSurfaceHosting, GhosttyConfiguring {
    enum Call: Equatable {
        /// `queuedAt`: when the turn that created it was put on the main queue.
        case create(String, queuedAt: Int)
        /// `at`: the stamp of the destroy itself.
        case destroy(String, at: Int)
    }

    /// Where the stamps of `calls` come from: a hand driven main queue's in the pane
    /// tests, which check the turn a surface was created in against the destroys
    /// before it (`ViewerSurfaceGate`); 0 for both otherwise.
    struct Stamps {
        var queuedAt: () -> Int = { 0 }
        var stamp: () -> Int = { 0 }
    }

    private let stamps: Stamps
    var failCreate = false
    private(set) var calls: [Call] = []
    private(set) var commands: [String: String] = [:]
    private(set) var grids: [String: OwnPaneGrid] = [:]
    /// The clipboard each surface was made with.
    private(set) var clipboards: [String: Bool] = [:]
    private(set) var imposed: [(TerminalSize?, String)] = []
    private var views: [String: NSView] = [:]

    init(stamps: Stamps = Stamps()) { self.stamps = stamps }

    var created: [String] { calls.compactMap { if case .create(let id, _) = $0 { id } else { nil } } }
    var destroyed: [String] { calls.compactMap { if case .destroy(let id, _) = $0 { id } else { nil } } }

    func createSurface(id: String, command: String, grid: OwnPaneGrid?, clipboard: Bool) throws {
        if failCreate { throw SurfaceHostError.surfaceFailed }
        calls.append(.create(id, queuedAt: stamps.queuedAt()))
        commands[id] = command
        grids[id] = grid
        clipboards[id] = clipboard
        views[id] = NSView()
    }
    func destroySurface(id: String) {
        calls.append(.destroy(id, at: stamps.stamp()))
        grids[id] = nil
        views[id] = nil
        observers[id] = nil
    }
    /// Whether a surface takes every grid imposed at once (most tests), or keeps
    /// `sizes` until the test reports a grid (`report(grid:for:)`).
    var followsImpose = true
    var sizes: [String: TerminalSize] = [:]
    private var observers: [String: @MainActor (TerminalSize) -> Void] = [:]

    func impose(grid: TerminalSize?, on id: String) {
        imposed.append((grid, id))
        if followsImpose, let grid { sizes[id] = grid }
    }
    func view(id: String) -> NSView? { views[id] }
    func size(id: String) -> TerminalSize? { sizes[id] }
    func observeGrid(id: String, _ handler: @escaping @MainActor (TerminalSize) -> Void) {
        observers[id] = handler
    }

    /// The surface `id` took `grid`, as the view's `synchronizeMetrics` reports it.
    func report(grid: TerminalSize, for id: String) {
        sizes[id] = grid
        observers[id]?(grid)
    }

    // MARK: The configuration

    /// What this host claims libghostty resolved, and what it would have resolved
    /// without Wietty's overlay. Settable so a test can put the two out of step,
    /// which is the state the Settings toggle has to describe rather than hide.
    var desktopNotifications: (effective: Bool, userConfig: Bool) = (true, true)
    /// How many times the setting asked for the config to be re-read. A write that
    /// does not reload leaves every open terminal on the old value, and nothing on
    /// screen would say so.
    private(set) var reloadCount = 0
    /// What `desktopNotifications` becomes on the next reload, for the case the real
    /// host has after its file was rewritten: a resolved value that changes because
    /// the config underneath it did. Nil leaves the value alone.
    var desktopNotificationsAfterReload: (effective: Bool, userConfig: Bool)?
    /// What the model must answer with, as the host's configuration resolves it.
    var terminalProfile = TerminalProfile.ghosttyDefault
    /// What `terminalProfile` becomes on the next reload.
    var profileAfterReload: TerminalProfile?
    var onProfileChanged: (@MainActor (TerminalProfile) -> Void)?
    func reloadConfig() {
        reloadCount += 1
        if let next = desktopNotificationsAfterReload { desktopNotifications = next }
        if let next = profileAfterReload { terminalProfile = next }
        onProfileChanged?(terminalProfile)
    }
    /// The profile changing with no reload, as when the first surface knows its cell size.
    func emitProfile(_ profile: TerminalProfile) {
        terminalProfile = profile
        onProfileChanged?(profile)
    }
}

/// Builds terminal models as the app does, and refuses the next one when told to: the
/// one way left for an open to fail after setup, which the store's failure paths are
/// tested with.
@MainActor
final class RefusingModels {
    struct Refused: LocalizedError {
        var errorDescription: String? { "The terminal could not be opened." }
    }

    var refuseNext = false

    var make: @MainActor (TerminalSize, Int, TerminalProfile, TerminalModelEffects) throws
        -> any TerminalScreenModel {
        // Strongly: the closure holds this box and the box holds nothing back, so
        // there is no cycle, and a test that drops its own reference to the box
        // still has its refusals.
        { size, lines, profile, effects in
            if self.refuseNext {
                self.refuseNext = false
                throw Refused()
            }
            return try GhosttyVtScreenModel(size: size, scrollbackLines: lines, profile: profile,
                                            effects: effects)
        }
    }
}

extension DesktopNotificationSetting {
    /// A setting over a fake host and a file under a fresh temporary directory.
    ///
    /// Every construction in the suite goes through this, for one reason that is not
    /// convenience: the real `GhosttyOverrideFile` is the developer's own
    /// `~/.config/wietty/ghostty.cfg`, and a test that built the setting with its
    /// default would read it, while one that exercised the toggle would rewrite it.
    ///
    /// - Parameter overriding: makes the host report a value that disagrees with the
    ///   user's own config, which is the state the Settings tab has to explain rather
    ///   than hide.
    @MainActor
    static func fake(overriding: Bool = false) -> DesktopNotificationSetting {
        let host = FakeSurfaceHost()
        if overriding { host.desktopNotifications = (effective: false, userConfig: true) }
        return DesktopNotificationSetting(host: host, file: .temporary())
    }
}

extension GhosttyOverrideFile {
    /// A file under a directory that does not exist yet, so a test covers the
    /// creating-it path the real first write takes.
    static func temporary() -> GhosttyOverrideFile {
        GhosttyOverrideFile(url: TestScratch.root
            .appendingPathComponent("\(UUID().uuidString)/ghostty.cfg"))
    }
}

/// A server socket path for a stack a test builds: `wty-<pid>-<n>.sock`, with `n` from
/// a million up so it never meets a bridge's number. The suite builds many stacks in
/// the app's one process, and `LocalSocketPaths.server()` names the process. A stack
/// stops its server (and unlinks this) when it is shut down or released; one that a
/// test leaked until the process ended is removed by the next launch's
/// `LocalSocketPaths.sweep`, which recognises the name and finds its pid gone.
func testServerSocketPath() -> String {
    TestServerSockets.lock.lock()
    TestServerSockets.last += 1
    let number = TestServerSockets.last
    TestServerSockets.lock.unlock()
    // The temp directory fits, or every socket test fails anyway.
    return (try? LocalSocketPaths.bridge(number)) ?? shortSocketPath("gst")
}

private enum TestServerSockets {
    static let lock = NSLock()
    nonisolated(unsafe) static var last = 1_000_000
}

extension GhosttyStack {
    /// A stack for a test: its local socket server on a path of its own
    /// (`testServerSocketPath()`). Its terminals are read from their open, as every
    /// stack's are.
    static func testing(profile: TerminalProfile = .ghosttyDefault,
                        models: RefusingModels? = nil) -> GhosttyStack {
        if let models {
            return GhosttyStack(localSocketPath: testServerSocketPath(), profile: profile,
                                makeScreenModel: models.make)
        }
        return GhosttyStack(localSocketPath: testServerSocketPath(), profile: profile)
    }
}

extension TerminalStack {
    /// The same, through the app's composition root, over a fake host (a fresh one
    /// unless the test reads it back) and a helper path that passes the check.
    ///
    /// The models start from `ghosttyDefault` and not from the sandbox's saved profile,
    /// which the test host's own window writes when it connects to its server.
    static func testing(host: FakeSurfaceHost = FakeSurfaceHost(),
                        helperPath: String? = "/usr/bin/true",
                        models: RefusingModels? = nil) -> TerminalStack {
        if let models {
            return TerminalStack(ghosttyHost: host, helperPath: helperPath,
                                 localSocketPath: testServerSocketPath(), savedProfile: .ghosttyDefault,
                                 makeScreenModel: models.make)
        }
        return TerminalStack(ghosttyHost: host, helperPath: helperPath,
                             localSocketPath: testServerSocketPath(), savedProfile: .ghosttyDefault)
    }
}

// MARK: Panes with no libghostty and no helper

/// The surface host as a pane uses it, with plain views and no libghostty: what a test
/// of the app's local pane needs when it is not about the surface itself.
@MainActor
final class PlainPaneHost: PaneSurfaceHosting {
    private(set) var created: [String] = []
    private(set) var destroyed: [String] = []
    private var views: [String: NSView] = [:]

    func createSurface(id: String, command: String, grid: OwnPaneGrid?, clipboard: Bool) throws {
        created.append(id)
        views[id] = NSView()
    }
    func destroySurface(id: String) {
        destroyed.append(id)
        views[id] = nil
    }
    func impose(grid: TerminalSize?, on id: String) {}
    func view(id: String) -> NSView? { views[id] }
    func size(id: String) -> TerminalSize? { nil }
    func observeGrid(id: String, _ handler: @escaping @MainActor (TerminalSize) -> Void) {}
}

/// A bridge whose helper is there from the start: it starts each link it is given at
/// once, as `TerminalBridge` does once its helper has connected, and writes nothing.
final class StartingBridge: ViewerBridging, @unchecked Sendable {
    let helperSocketPath = "/tmp/wty-none.sock"
    private let lock = NSLock()
    private var link: (any TerminalStreamLink)?
    private var holds = false
    private var gone: (@Sendable () -> Void)?

    init(link: any TerminalStreamLink) { start(link) }

    var holdsClaimsUntilReset: Bool {
        get { lock.withLock { holds } }
        set { lock.withLock { holds = newValue } }
    }
    var onHelperGone: (@Sendable () -> Void)? {
        get { lock.withLock { gone } }
        set { lock.withLock { gone = newValue } }
    }
    func claim(cols: Int, rows: Int) -> Bool { true }
    func resetClaims() {}

    /// The helper went away by itself: as the real bridge, the link is stopped and the
    /// owner told.
    func helperWentAway() {
        let current = lock.withLock { link }
        current?.stop()
        onHelperGone?()
    }
    func reconnect(with newLink: any TerminalStreamLink) {
        let old = lock.withLock { link }
        start(newLink)
        old?.stop()
    }
    func stop() {
        let current = lock.withLock { () -> (any TerminalStreamLink)? in
            defer { link = nil }
            return link
        }
        current?.stop()
    }

    private func start(_ newLink: any TerminalStreamLink) {
        lock.withLock { link = newLink }
        newLink.onMessage = { _ in }
        newLink.onEnded = { _ in }
        newLink.start()
    }
}

/// A link a test ends by hand, with the reason it chooses.
final class HandEndedLink: TerminalStreamLink, @unchecked Sendable {
    private let lock = NSLock()
    private var messageHandler: (@Sendable (StreamMessage) -> Void)?
    private var endHandler: (@Sendable (TerminalEndReason) -> Void)?

    var onMessage: (@Sendable (StreamMessage) -> Void)? {
        get { lock.withLock { messageHandler } }
        set { lock.withLock { messageHandler = newValue } }
    }
    var onEnded: (@Sendable (TerminalEndReason) -> Void)? {
        get { lock.withLock { endHandler } }
        set { lock.withLock { endHandler = newValue } }
    }
    func start() {}
    func stop() {}
    func send(_ bytes: [UInt8]) {}
    func claim(cols: Int, rows: Int) {}

    func deliver(_ message: StreamMessage) { onMessage?(message) }
    func end(_ reason: TerminalEndReason) { onEnded?(reason) }
}

/// Every bridge `TerminalPanes.plain` made, in order.
@MainActor
final class PlainBridges {
    private(set) var all: [StartingBridge] = []
    func add(_ bridge: StartingBridge) { all.append(bridge) }
}

extension TerminalPanes {
    /// Panes on the main queue and the real clock, with plain surfaces and bridges that
    /// start their link at once, and every link made by `makeLink`.
    static func plain(host: PlainPaneHost = PlainPaneHost(), bridges: PlainBridges = PlainBridges(),
                      makeLink: @escaping @MainActor (PaneSessionRef) -> (any TerminalStreamLink)?)
        -> TerminalPanes {
        TerminalPanes(dependencies: Dependencies(
            host: host,
            helperPath: "/usr/bin/true",
            makeLink: makeLink,
            makeBridge: {
                let bridge = StartingBridge(link: $0)
                bridges.add(bridge)
                return bridge
            },
            now: { ProcessInfo.processInfo.systemUptime },
            schedule: { delay, work in
                let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                return { item.cancel() }
            },
            toMain: { work in DispatchQueue.main.async { MainActor.assumeIsolated { work() } } },
            nextTurn: { work in DispatchQueue.main.async { MainActor.assumeIsolated { work() } } }))
    }
}
