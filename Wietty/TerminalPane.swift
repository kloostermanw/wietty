import AppKit
import Foundation
import Observation
import OSLog
import WiettyCore
import WiettyShared

/// What a pane needs of the surface host. `GhosttySurfaceHost` is the one in the app;
/// a test hands in its own.
@MainActor
protocol PaneSurfaceHosting: AnyObject {
    /// A surface running `command` (the helper pointed at the pane's bridge), told the
    /// pane's size and every user action through `grid`. With `clipboard` false a
    /// program in it can neither read nor write the clipboard.
    func createSurface(id: String, command: String, grid: OwnPaneGrid?, clipboard: Bool) throws
    func destroySurface(id: String)
    func impose(grid: TerminalSize?, on id: String)
    func view(id: String) -> NSView?
    /// The surface's grid now, as libghostty has it.
    func size(id: String) -> TerminalSize?
    /// Every grid the surface reports from now on, until it is destroyed.
    func observeGrid(id: String, _ handler: @escaping @MainActor (TerminalSize) -> Void)
}

extension GhosttySurfaceHost: PaneSurfaceHosting {}

/// What a pane differs in by its source: everything else of a pane of this Mac's own
/// terminal and of one of another Mac is the same (spec section 5, D4).
///
/// | | Local | Another Mac |
/// |---|---|---|
/// | Grid claim | on show | on a user action |
/// | Clipboard (OSC 52) | allowed | denied |
/// | Reconnect | silent, without end | with the bar, for two minutes |
/// | A close request of the surface | closes the row | nothing |
/// | The stopped screen | held back, and not while this window acts on the row | at once |
/// | A refused pane | Reconnect, and a helper that went is made again once | the message |
struct TerminalPanePolicy: Equatable {
    /// Whether the pane claims the grid as it shows the terminal (`OwnPaneGrid`'s
    /// `viewer` is the opposite), or only on a user action.
    var claimsOnShow: Bool
    /// Whether a program in the surface may use the clipboard.
    var clipboard: Bool
    /// Whether a lost link shows the reconnect bar.
    var showsReconnectBar: Bool
    /// Whether a lost link is made again for ever, rather than for
    /// `RemoteReconnectPolicy.automaticPhase` and then on the button.
    var retriesForever: Bool
    /// Whether a close request of a live surface (the `close_surface` key binding)
    /// closes the row.
    var closeRequestClosesRow: Bool
    /// Whether the stopped screen waits: `TerminalPaneView.endedDelay` once the
    /// pane's link ended, and for as long as this window's own action on the row is
    /// awaited. The state that settles the pane (a restart's new session, a close)
    /// crosses the local socket long before either is over, so in transit the screen
    /// is never seen. A pane of another Mac draws it at once, with its Restart held
    /// while its section is busy.
    var holdsBackStoppedScreen: Bool
    /// Whether a refused pane offers Reconnect, which makes it again from nothing
    /// (`TerminalPanes.reopen`), and a pane whose helper went away is made again once
    /// by itself. The session may well run: nothing of a refusal says it ended.
    var reopensRefused: Bool

    static let local = TerminalPanePolicy(claimsOnShow: true, clipboard: true, showsReconnectBar: false,
                                          retriesForever: true, closeRequestClosesRow: true,
                                          holdsBackStoppedScreen: true, reopensRefused: true)
    static let remote = TerminalPanePolicy(claimsOnShow: false, clipboard: false, showsReconnectBar: true,
                                           retriesForever: false, closeRequestClosesRow: false,
                                           holdsBackStoppedScreen: false, reopensRefused: false)

    static func of(_ source: SectionSource) -> TerminalPanePolicy {
        switch source {
        case .local: .local
        case .connection: .remote
        }
    }
}

/// What a pane needs of its bridge. `TerminalBridge` is the one in the app; a
/// test hands in its own. See `TerminalBridge` for what each member promises.
protocol ViewerBridging: AnyObject, Sendable {
    var helperSocketPath: String { get }
    var holdsClaimsUntilReset: Bool { get set }
    var onHelperGone: (@Sendable () -> Void)? { get set }
    @discardableResult func claim(cols: Int, rows: Int) -> Bool
    func resetClaims()
    func reconnect(with newLink: any TerminalStreamLink)
    func stop()
}

extension TerminalBridge: ViewerBridging {}

/// A link as the bridge is handed it, telling its owner what the bridge cannot: that it
/// delivered its first snapshot, each `resize`, and its end, each tagged with the link's
/// generation so the owner can drop what a replaced link still reports.
///
/// The bridge sets `onMessage` and `onEnded` when it starts the link; this wraps them,
/// so the bridge's handler runs first (the snapshot is written to the helper, the end
/// marks the bridge's held claims) and the owner is told after, on the link's thread.
/// `TerminalBridge` is not changed for it.
///
/// ## Holding a snapshot
///
/// With `holdsSnapshots`, a `snapshot` is not handed to the bridge (which writes it to
/// the helper at once) until the owner releases it. The `resize` before it on this link
/// reaches the surface by another route (the main actor's grid, the view's size, then
/// `ghostty_surface_set_size` some turns later), and a snapshot parsed at the surface's
/// old grid and resized after is not the server's screen (step 5 measurement, R1 at
/// another grid and RECONNECT). The link's callback blocks here, as it blocks in the
/// bridge's write: that is the backpressure, and since a link delivers one message at a
/// time, nothing behind the snapshot overtakes it. The owner is told through `observe`
/// (`.snapshotWaiting`) and answers with `releaseSnapshot(token:pass:)`.
///
/// While it holds, the owner may have it ask the surface its size (`askSize(token:)`):
/// the held callback, on the link's thread, hands the bridge's handler a `data` message
/// with `CSI 18 t`, which the bridge writes to the helper like any output, and goes on
/// holding. The surface's answer comes back as input, which `send` passes through the
/// pane's `SizeAnswerFilter` before anything reaches the other Mac.
///
/// Only the snapshot is held. A `resize` during live output is passed on as it comes,
/// with nothing held behind it: an owner dragging its window would otherwise stall its
/// own output on every step.
///
/// `stop()` releases a held snapshot first, and drops it, before it stops the inner
/// link (whose `stop()` waits for a running callback, this one included): so a stop on
/// the main actor, where the release would have come from, never waits for itself. The
/// bridge stops the link it replaces and the link it has when it stops, so a
/// replacement and a close both release. A snapshot released after a stop is dropped,
/// never written.
final class ObservedLink: TerminalStreamLink, @unchecked Sendable {
    enum Event: Sendable {
        case snapshot
        case resize(TerminalSize, own: Bool)
        case ended(TerminalEndReason)
        /// A snapshot is held until `releaseSnapshot(token:pass:)` with this token.
        case snapshotWaiting(token: Int)
    }

    private let inner: any TerminalStreamLink
    private let observe: @Sendable (Event) -> Void
    private let holdsSnapshots: Bool
    private let lock = NSLock()
    private var messageHandler: (@Sendable (StreamMessage) -> Void)?
    private var endHandler: (@Sendable (TerminalEndReason) -> Void)?
    private var snapshotSeen = false
    private let answers: SizeAnswerFilter?
    // The hold, under `lock`.
    private enum Command { case query(Int), release(pass: Bool) }
    private var stopped = false
    private var holdToken = 0
    private var held: (token: Int, wake: DispatchSemaphore)?
    private var commands: [Command] = []

    /// - Parameter holdsSnapshots: hold every snapshot until the owner releases it.
    /// - Parameter answers: the pane's filter, through which every byte from the helper
    ///   passes on its way to the other Mac, and which `askSize` arms.
    /// - Parameter observe: called on the link's thread, after the bridge's handler
    ///   (before it, for `.snapshotWaiting`), and must return at once (hop, never wait
    ///   on the main thread).
    init(_ inner: any TerminalStreamLink, holdsSnapshots: Bool = false, answers: SizeAnswerFilter? = nil,
         observe: @escaping @Sendable (Event) -> Void) {
        self.inner = inner
        self.holdsSnapshots = holdsSnapshots
        self.answers = answers
        self.observe = observe
    }

    var onMessage: (@Sendable (StreamMessage) -> Void)? {
        get { lock.withLock { messageHandler } }
        set {
            lock.withLock { messageHandler = newValue }
            inner.onMessage = newValue.map { handler -> @Sendable (StreamMessage) -> Void in
                { [weak self] message in
                    if case .snapshot = message, let self, self.holdsSnapshots {
                        guard self.hold(handler) else { return }
                    }
                    handler(message)
                    self?.observed(message)
                }
            }
        }
    }

    /// Whether a snapshot is held now. For tests.
    var isHoldingSnapshot: Bool { lock.withLock { held != nil } }

    /// Whether this retires a link (it observes an `InertLink`). For tests.
    var isInert: Bool { inner is InertLink }

    /// Releases the snapshot held under `token`: passed on to the bridge when `pass`,
    /// else dropped. Nothing for another token, or when none is held. Never blocks.
    func releaseSnapshot(token: Int, pass: Bool) {
        command(.release(pass: pass), token: token)
    }

    /// Has the held callback write `CSI 18 t` to the surface, and go on holding. The
    /// caller has armed the filter (`SizeAnswerFilter.queried()`, which numbered it
    /// `query`) first; a query that is never written (another token, nothing held, the
    /// link stopped first) is withdrawn from it here or at the stop. A query taken off
    /// the queue whose write the bridge then skips (the link replaced in between) is not
    /// seen here: the owner expires it. Whether it was queued. Never blocks.
    @discardableResult
    func askSize(token: Int, query: Int) -> Bool {
        let queued = command(.query(query), token: token)
        if !queued { answers?.withdrawn(query) }
        return queued
    }

    @discardableResult
    private func command(_ command: Command, token: Int) -> Bool {
        let wake = lock.withLock { () -> DispatchSemaphore? in
            guard !stopped, let held, held.token == token else { return nil }
            commands.append(command)
            return held.wake
        }
        wake?.signal()
        return wake != nil
    }

    /// On the link's thread: holds until the owner releases the snapshot or the link is
    /// stopped, writing each size query it is asked for. Whether to pass it on.
    private func hold(_ handler: @Sendable (StreamMessage) -> Void) -> Bool {
        let (token, wake) = lock.withLock { () -> (Int, DispatchSemaphore?) in
            guard !stopped else { return (0, nil) }
            holdToken += 1
            let wake = DispatchSemaphore(value: 0)
            held = (holdToken, wake)
            commands = []
            return (holdToken, wake)
        }
        guard let wake else { return false }
        observe(.snapshotWaiting(token: token))
        while true {
            wake.wait()
            let next = lock.withLock { () -> Command? in
                guard !stopped, !commands.isEmpty else { return nil }
                return commands.removeFirst()
            }
            switch next {
            case nil:
                // Stopped: what `stop()` took off the queue it withdrew.
                if lock.withLock({ stopped }) { return false }
            case .query?:
                // As output from the other Mac: the bridge writes it to the helper, unless
                // this link is no longer the bridge's by then.
                handler(.data(SizeAnswerScanner.query))
            case .release(let pass)?:
                return lock.withLock {
                    held = nil
                    return pass && !stopped
                }
            }
        }
    }

    var onEnded: (@Sendable (TerminalEndReason) -> Void)? {
        get { lock.withLock { endHandler } }
        set {
            lock.withLock { endHandler = newValue }
            inner.onEnded = newValue.map { handler -> @Sendable (TerminalEndReason) -> Void in
                { [observe] reason in
                    handler(reason)
                    observe(.ended(reason))
                }
            }
        }
    }

    func start() { inner.start() }

    /// Releases and drops a held snapshot, then stops the inner link (which waits for a
    /// running callback; the held one returns at once now).
    func stop() {
        let (wake, unwritten) = lock.withLock { () -> (DispatchSemaphore?, [Int]) in
            stopped = true
            let queries = commands.compactMap { if case .query(let query) = $0 { query } else { nil } }
            commands = []
            defer { held = nil }
            return (held?.wake, queries)
        }
        // Queries asked and never written: no answer comes for them. What the filter
        // holds back is passed on by the next read.
        for query in unwritten { answers?.withdrawn(query) }
        wake?.signal()
        inner.stop()
    }

    /// Input from the helper, without the surface's answers to the pane's size queries.
    func send(_ bytes: [UInt8]) {
        let passed = answers?.filter(bytes) ?? bytes
        guard !passed.isEmpty else { return }
        inner.send(passed)
    }
    func claim(cols: Int, rows: Int) { inner.claim(cols: cols, rows: rows) }

    private func observed(_ message: StreamMessage) {
        switch message {
        case .snapshot:
            let first = lock.withLock { () -> Bool in
                defer { snapshotSeen = true }
                return !snapshotSeen
            }
            if first { observe(.snapshot) }
        case let .resize(cols, rows, own):
            observe(.resize(TerminalSize(cols: cols, rows: rows), own: own))
        case .data, .repaint, .hello, .error, .ended:
            break
        }
    }
}

/// A link that never starts anything, never delivers and never ends: what the bridge is
/// handed to retire a link that timed out when no new link follows at once, since
/// `TerminalBridge` stops a link only by replacing it or by stopping altogether.
final class InertLink: TerminalStreamLink, @unchecked Sendable {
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
}

/// The pane of one terminal, of this Mac or of another, while it is shown: its surface,
/// the `TerminalBridge` the surface's helper connects to, the pane's grid, the current
/// link, and the reconnect policy with its one timer. What differs by source is
/// `policy` (`TerminalPanePolicy`), and nothing else.
///
/// **Lifetime.** Made by `TerminalPanes.open` when the pane is shown and closed by
/// `TerminalPanes.close` when it is hidden; showing it again makes a new one, with a
/// new surface and a new attach (D3). Nothing is kept across a hide: a viewer that
/// became the grid's owner would otherwise claim again when its surface came back on
/// display.
///
/// **The surface.** Created no sooner than the main turn after `open`, and after any
/// destroy of a pane's surface (`ViewerSurfaceGate`): R8 of the step 5 measurement
/// found a surface created in the turn of a destroy could receive the destroyed one's
/// late messages. The host drains libghostty's mailbox on destroy too; this is the
/// second line. Its id is `rv:<connection>:<session>:<n>` for a terminal of another
/// Mac and `lv:<session>:<n>` for one of this Mac, `n` counting every creation.
///
/// **Links.** Each is made when it is needed (`TerminalPanes.Dependencies.makeLink`):
/// for another Mac from the connection the store holds at that moment, so an edited
/// host or token is used by the next attempt; a connection gone from the store ends
/// the pane in `refused("Connection removed")`. A lost link is replaced on the same
/// bridge (`reconnect(with:)`), never with a new surface. Which link and when is
/// `RemoteReconnectPolicy`'s, which for a pane of this Mac never stops trying.
///
/// **Ends.** `sessionEnded` keeps the bridge, the helper and the surface, so the last
/// screen stays; a helper that goes away after that stops the bridge and still keeps
/// the surface. A refusal (and a surface or bridge that could not be made, and a
/// helper that went away before any end) keeps nothing: the bridge is stopped and the
/// surface destroyed at once.
///
/// **Threads.** The byte path is the bridge's and the link's, off the main actor. What
/// the link's thread reports (snapshot, resize, end) and the bridge's helper thread
/// reports (helper gone) reaches this type through `toMain`, asynchronously and never
/// waiting, in the stream's order; each is checked against the current link's
/// generation and against `close()`.
@MainActor
@Observable
final class TerminalPane {
    typealias Cancel = @MainActor () -> Void

    private static let log = Logger(subsystem: "eu.kloosterman.wietty", category: "terminal-pane")

    /// What is shown when the pane cannot be made at all.
    static let surfaceFailedText = "The terminal could not be shown on this Mac."
    /// What is shown when the helper between the surface and the bridge went away.
    static let helperGoneText = "The terminal's view on this Mac stopped."

    /// Surface ids, process wide, on the main actor.
    private static var lastCreation = 0

    let ref: PaneSessionRef
    /// What this pane does differently for its source.
    let policy: TerminalPanePolicy

    /// What the pane shows; see `RemoteReconnectPolicy.State`.
    private(set) var state: RemoteReconnectPolicy.State = .connecting
    /// The surface while it exists.
    private(set) var surfaceId: String?

    private let dependencies: TerminalPanes.Dependencies
    private let gate: ViewerSurfaceGate
    @ObservationIgnored private var reconnect: RemoteReconnectPolicy
    /// A close request of this pane's surface was passed on as a row close: the row
    /// is closed once, however often the binding is pressed.
    @ObservationIgnored private var closeRequestPassed = false
    @ObservationIgnored private var bridge: (any ViewerBridging)?
    @ObservationIgnored private var grid: OwnPaneGrid?
    /// The generation of the current link; what an older one reports is dropped.
    @ObservationIgnored private var generation = 0
    /// The current link has been made and has not ended.
    @ObservationIgnored private var linkOut = false
    @ObservationIgnored private var timer: Cancel?
    /// The attempt timeout of the current link, and the generation it is for.
    @ObservationIgnored private var watchdog: Cancel?
    @ObservationIgnored private var watchdogGeneration: Int?
    @ObservationIgnored private var closed = false
    /// The current link, whose held snapshot this pane releases.
    @ObservationIgnored private var currentLink: ObservedLink?
    /// The grid the view was last given (`impose`), nil for the pane's own size.
    @ObservationIgnored private var shownGrid: TerminalSize?
    /// A snapshot of the current link held until the terminal has `target`;
    /// `reported` once the surface reported that grid (only then is the terminal asked);
    /// `asked` the last size query asked for this hold, the only one whose answer counts
    /// for it.
    @ObservationIgnored private var heldSnapshot: (token: Int, target: TerminalSize, reported: Bool, asked: Int?)?
    @ObservationIgnored private var holdLimit: Cancel?
    /// The next size query after an answer that named another grid.
    @ObservationIgnored private var requery: Cancel?
    /// Takes the surface's answers to the size queries out of its input; one per pane,
    /// shared by its links (the answer comes back whichever link the bridge has then).
    @ObservationIgnored private var answers: SizeAnswerFilter?
    /// The last size query this pane asked, until its answer arrives or it expires.
    @ObservationIgnored private var pendingQuery: Int?
    /// Gives up on `pendingQuery` `sizeQueryExpiry` after the hold it was asked for ended
    /// without its answer.
    @ObservationIgnored private var queryExpiry: Cancel?
    /// The query `queryExpiry` gives up on, while it runs.
    @ObservationIgnored private var expiringQuery: Int?

    /// How long after its hold ended a size query still unanswered is given up on. A
    /// query can be lost without a trace: taken off the link's queue, then the link is
    /// replaced and the bridge skips its write. Its answer would then be waited for for
    /// the pane's life: an ESC typed last in a read held until the next key, every later
    /// hold unable to ask (one query out per pane) and passed only by its bound, and a
    /// program's own `CSI 18 t` answer eaten. The same for a terminal that does not answer.
    static let sizeQueryExpiry: TimeInterval = 1

    /// How soon the terminal is asked its size again after an answer naming another grid.
    static let sizeQueryRetry: TimeInterval = 0.01

    /// How long a snapshot is held at most for the surface to take the grid the view
    /// was given; past it the snapshot is passed on anyway.
    static let snapshotHoldLimit: TimeInterval = 1

    /// How long a link may take from being handed to the bridge to its first snapshot
    /// before it counts as lost. For the first link this runs from the show, so it also
    /// covers a helper that never connects to the bridge (no link is ever started).
    static let attemptTimeout: TimeInterval = 15

    init(ref: PaneSessionRef, dependencies: TerminalPanes.Dependencies, gate: ViewerSurfaceGate) {
        let policy = TerminalPanePolicy.of(ref.source)
        self.ref = ref
        self.policy = policy
        reconnect = RemoteReconnectPolicy(automaticPhase: policy.retriesForever
                                          ? .infinity : RemoteReconnectPolicy.automaticPhase)
        self.dependencies = dependencies
        self.gate = gate
    }

    /// The view of the surface, for the pane's container. Nil before the surface is
    /// made, after a refusal and after `close()`.
    var surfaceView: NSView? { surfaceId.flatMap { dependencies.host.view(id: $0) } }

    /// Makes the surface, its bridge and the first link, on a later main turn. Only
    /// `TerminalPanes` calls it, once.
    fileprivate func start() {
        gate.afterDestroys { [weak self] in self?.show() }
    }

    /// The reconnect button: in `reconnecting` an attempt now, in `waiting` an attempt
    /// now and a new 2 minutes. Nothing in any other state.
    func reconnectPressed() {
        guard !closed else { return }
        let step = reconnect.reconnectPressed(now: dependencies.now())
        guard step != .none else { return }
        cancelTimer()
        publish()
        carryOut(step)
    }

    /// Stops the timers, the grid and the bridge (which stops the link), and destroys
    /// the surface. Idempotent. Nothing of this pane runs after it; the helper exits as
    /// its socket closes. Only `TerminalPanes` calls it, when the last open of the pane
    /// is closed, so a pane SwiftUI still shows is never closed under it.
    fileprivate func close() {
        guard !closed else { return }
        closed = true
        tearDown()
    }

    /// Takes a close request of the surface whose child (the helper) is alive, and says
    /// whether it closes the row: only for a source whose policy says so, while the
    /// pane is live, and once. A helper's end leaves the pane not live (`helperGone`
    /// fails it, or it had ended already), so a request decided after it closes nothing.
    fileprivate func takeCloseRequest() -> Bool {
        guard !closed, policy.closeRequestClosesRow, state == .live, !closeRequestPassed else { return false }
        closeRequestPassed = true
        return true
    }

    // MARK: Showing

    private func show() {
        guard !closed else { return }
        guard let inner = dependencies.makeLink(ref) else {
            reconnect.connectionRemoved()
            publish()
            return
        }
        let toMainForAnswers = dependencies.toMain
        answers = SizeAnswerFilter { [weak self] answer in
            toMainForAnswers { [weak self] in self?.sizeAnswered(answer) }
        }
        let bridge: any ViewerBridging
        do {
            bridge = try dependencies.makeBridge(observed(inner))
        } catch {
            Self.log.error("no bridge for a pane: \(String(describing: error), privacy: .public)")
            fail(Self.surfaceFailedText)
            return
        }
        // Claims made between a link's end and the grid's reset never reach the next
        // link (see `TerminalBridge.holdsClaimsUntilReset`), as for the own pane.
        bridge.holdsClaimsUntilReset = true
        let toMain = dependencies.toMain
        bridge.onHelperGone = { [weak self] in
            toMain { [weak self] in self?.helperGone() }
        }
        self.bridge = bridge

        Self.lastCreation += 1
        let id = switch ref.source {
        case .local: "lv:\(ref.session):\(Self.lastCreation)"
        case .connection(let connection): "rv:\(connection.uuidString):\(ref.session):\(Self.lastCreation)"
        }
        let host = dependencies.host
        let grid = OwnPaneGrid(viewer: !policy.claimsOnShow, claim: { [weak bridge] size in
            bridge?.claim(cols: size.cols, rows: size.rows) ?? false
        }, resetClaims: { [weak bridge] in
            bridge?.resetClaims()
        }, impose: { [weak host, weak self] size in
            host?.impose(grid: size, on: id)
            self?.imposed(size)
        })
        self.grid = grid
        do {
            try host.createSurface(id: id,
                                   command: TerminalPanes.command(helper: dependencies.helperPath,
                                                                  socket: bridge.helperSocketPath),
                                   grid: grid, clipboard: policy.clipboard)
        } catch {
            Self.log.error("no surface for a pane: \(String(describing: error), privacy: .public)")
            fail(Self.surfaceFailedText)
            return
        }
        surfaceId = id
        host.observeGrid(id: id) { [weak self] reported in self?.surfaceReported(reported) }
        armWatchdog()
    }

    /// `inner`, a new link to the session, observed under a new generation.
    private func observed(_ inner: any TerminalStreamLink) -> any TerminalStreamLink {
        generation += 1
        linkOut = true
        let tag = generation
        let toMain = dependencies.toMain
        let link = ObservedLink(inner, holdsSnapshots: true, answers: answers) { [weak self] event in
            toMain { [weak self] in self?.linkReported(event, generation: tag) }
        }
        currentLink = link
        return link
    }

    // MARK: What the link and the bridge report, on the main actor

    private func linkReported(_ event: ObservedLink.Event, generation tag: Int) {
        guard !closed, tag == generation else { return }
        switch event {
        case .snapshot:
            cancelWatchdog()
            reconnect.snapshotDelivered(now: dependencies.now())
            publish()
        case let .resize(size, own):
            grid?.resizeReceived(size, own: own)
        case .snapshotWaiting(let token):
            // After the `resize` before it on this link: the hops keep the link's order,
            // so the grid has decided what the view shows, and imposed it.
            snapshotWaiting(token: token)
        case .ended(let reason):
            cancelWatchdog()
            linkOut = false
            if reason == .connectionLost {
                // The bridge holds claims from the end until this reset.
                grid?.linkLost()
            }
            let step = reconnect.linkEnded(reason, now: dependencies.now())
            publish()
            carryOut(step)
        }
    }

    /// The current link took longer than `attemptTimeout` to deliver its snapshot: it
    /// counts as lost. It is retired as a replaced link is (the bridge is handed an
    /// inert link, which stops it, so nothing more of it reaches the helper), and the
    /// policy proceeds as on any lost connection.
    private func attemptTimedOut() {
        guard !closed, !reconnect.isFinal, let bridge else { return }
        watchdog = nil
        watchdogGeneration = nil
        Self.log.error("a link of a pane delivered no snapshot within \(Self.attemptTimeout) s")
        dropHeldSnapshot()
        currentLink = nil
        // A new generation, so whatever the retired link still reports is dropped.
        generation += 1
        // Claims made from here go to the inert link and are never answered: the next
        // attempt resets the grid's count after it replaces this link (`attempt()`).
        linkOut = true
        // Observed too, so an answer to a size query still on its way is taken out.
        bridge.reconnect(with: ObservedLink(InertLink(), answers: answers) { _ in })
        // After the reconnect: an end of the retired link that marked the bridge's
        // claims held before it is cleared here.
        grid?.linkLost()
        let step = reconnect.linkEnded(.connectionLost, now: dependencies.now())
        publish()
        carryOut(step)
    }

    /// libghostty saw the surface's child, the helper, exit (a close request with
    /// `processAlive` false). The same as the bridge's report of the helper gone, which
    /// never comes for a helper that exited before it connected; whichever lands second
    /// finds the bridge gone and does nothing.
    fileprivate func childExited() {
        helperGone()
    }

    private func helperGone() {
        guard !closed, bridge != nil else { return }
        Self.log.error("the helper of a pane went away")
        if reconnect.isFinal {
            cancelWatchdog()
            bridge?.stop()
            bridge = nil
        } else {
            fail(Self.helperGoneText)
        }
    }

    // MARK: Carrying out the policy

    private func carryOut(_ step: RemoteReconnectPolicy.Step) {
        switch step {
        case .none:
            break
        case .attempt(let after) where after <= 0:
            attempt()
        case .attempt(let after):
            cancelTimer()
            timer = dependencies.schedule(after) { [weak self] in
                guard let self, !self.closed else { return }
                self.timer = nil
                self.attempt()
            }
        }
        afterStateChange()
    }

    /// A new link on the same bridge, made now (for another Mac, from the connection
    /// the store holds now).
    private func attempt() {
        guard !closed, !reconnect.isFinal, let bridge else { return }
        guard let inner = dependencies.makeLink(ref) else {
            reconnect.connectionRemoved()
            publish()
            afterStateChange()
            return
        }
        let replacing = linkOut
        // The replaced link's stop drops it too; this also forgets the hold here.
        dropHeldSnapshot()
        bridge.reconnect(with: observed(inner))
        if replacing {
            // Replacing a link that has not ended: the grid's count starts over as on
            // a loss, since a claim sent to it may never be answered. After the
            // reconnect, not before: the old link may end between the two, and the
            // bridge then holds claims until a reset, which must come after that end.
            // Once the reconnect has returned the old link is no longer the bridge's,
            // and its end holds nothing.
            grid?.linkLost()
        }
        armWatchdog()
    }

    /// What a final state keeps: after `ended` the bridge, helper and surface, until
    /// the pane is hidden, and nothing more is claimed; after `refused` nothing. The
    /// view does not show the kept surface: it draws the stopped screen in its place
    /// (`TerminalPaneContent`).
    private func afterStateChange() {
        switch reconnect.state {
        case .ended:
            cancelTimer()
            cancelWatchdog()
            grid?.stop()
        case .refused:
            tearDown()
        case .connecting, .live, .reconnecting, .waiting:
            break
        }
    }

    private func fail(_ message: String) {
        reconnect.failed(message)
        publish()
        tearDown()
    }

    private func tearDown() {
        cancelTimer()
        cancelWatchdog()
        // Before the bridge's stop, which stops the link and waits for its callback.
        dropHeldSnapshot()
        // The pane's input ends with its bridge: nothing left to give up on.
        cancelQueryExpiry()
        grid?.stop()
        grid = nil
        bridge?.stop()
        bridge = nil
        if let id = surfaceId {
            surfaceId = nil
            gate.destroy(id)
        }
    }

    // MARK: The held snapshot

    /// The current link holds a snapshot. Passed on at once when the view shows the
    /// pane's own size. Otherwise held until the terminal behind the surface has the grid
    /// the view was given: once the surface has reported that grid (at once if it has it
    /// already), the terminal is asked its size in band (`CSI 18 t`, through the held
    /// callback), again `sizeQueryRetry` after every answer naming another grid, and the
    /// snapshot passes on the answer that names it, or after `snapshotHoldLimit`.
    ///
    /// The surface's report alone is not enough: `ghostty_surface_set_size` changes the
    /// surface's grid at once, but libghostty resizes the terminal later on its IO
    /// thread, and a snapshot parsed before that is laid out at the old grid (measured
    /// on a real surface by `RemoteSurfaceMeasurementTests.r1ASnapshotAtAnotherGrid`).
    private func snapshotWaiting(token: Int) {
        dropHeldSnapshot()
        guard let target = shownGrid, let id = surfaceId else {
            currentLink?.releaseSnapshot(token: token, pass: true)
            return
        }
        heldSnapshot = (token, target, dependencies.host.size(id: id) == target, nil)
        holdLimit = dependencies.schedule(Self.snapshotHoldLimit) { [weak self] in
            guard let self, !self.closed, let held = self.heldSnapshot, held.token == token else { return }
            Self.log.error("""
                a pane's terminal did not reach \(held.target.cols)x\(held.target.rows) \
                within \(Self.snapshotHoldLimit) s; its snapshot is passed on anyway
                """)
            self.holdLimit = nil
            self.passHeldSnapshot()
        }
        askSize()
    }

    /// The grid handed to the view changed (`OwnPaneGrid` imposed it).
    private func imposed(_ size: TerminalSize?) {
        shownGrid = size
        guard let held = heldSnapshot else { return }
        guard let size, let id = surfaceId else {
            passHeldSnapshot()
            return
        }
        heldSnapshot = (held.token, size, dependencies.host.size(id: id) == size, held.asked)
        askSize()
    }

    /// The surface reported its grid.
    private func surfaceReported(_ size: TerminalSize) {
        guard !closed, let held = heldSnapshot, held.target == size else { return }
        heldSnapshot = (held.token, held.target, true, held.asked)
        askSize()
    }

    /// Asks the terminal its size, if a snapshot is held for a grid the surface has
    /// reported, and no query is outstanding (never more than one, also across links).
    private func askSize() {
        guard !closed, let held = heldSnapshot, held.reported, requery == nil,
              let answers, answers.outstanding == 0, let link = currentLink else { return }
        // Nothing is outstanding, so an expiry still set is for a query gone already.
        cancelQueryExpiry()
        // Armed before the query is written, so its answer cannot come first.
        let query = answers.queried()
        pendingQuery = query
        heldSnapshot = (held.token, held.target, held.reported, query)
        link.askSize(token: held.token, query: query)
    }

    /// The terminal answered a size query (its answer already taken out of the input).
    private func sizeAnswered(_ answer: SizeAnswerScanner.Answer) {
        guard !closed else { return }
        if answer.query == pendingQuery {
            pendingQuery = nil
            cancelQueryExpiry()
        }
        guard let held = heldSnapshot else { return }
        guard answer.query == held.asked else {
            // The answer to a query asked before this hold began (through a replaced
            // link, or one the bound passed): it may name the grid of a terminal that has
            // been resized since. It counts for nothing, but the pane's one query is free
            // again, so this hold asks its own.
            askSize()
            return
        }
        let size = answer.size
        if size == held.target {
            passHeldSnapshot()
        } else if requery == nil {
            requery = dependencies.schedule(Self.sizeQueryRetry) { [weak self] in
                guard let self else { return }
                self.requery = nil
                self.askSize()
            }
        }
    }

    private func passHeldSnapshot() {
        guard let held = heldSnapshot else { return }
        heldSnapshot = nil
        cancelHoldTimers()
        currentLink?.releaseSnapshot(token: held.token, pass: true)
        expireUnansweredQuery()
    }

    private func dropHeldSnapshot() {
        cancelHoldTimers()
        guard let held = heldSnapshot else { return }
        heldSnapshot = nil
        currentLink?.releaseSnapshot(token: held.token, pass: false)
        expireUnansweredQuery()
    }

    /// A hold ended with its query still unanswered: given up on `sizeQueryExpiry` from
    /// now, unless the answer comes first (`sizeAnswered`) or the pane closes. An answer
    /// later than that reaches the other Mac as input (see `SizeAnswerFilter.expire`).
    ///
    /// Counted from the first hold that ended with this query out: a later hold that ends
    /// while the expiry runs (it could not ask, the query being out) leaves it as it is,
    /// so a server that snapshots and drops within a second, or a button pressed again
    /// and again, cannot keep pushing the expiry out.
    private func expireUnansweredQuery() {
        guard let query = pendingQuery, let answers, answers.isOutstanding(query) else { return }
        if queryExpiry != nil, expiringQuery == query { return }
        cancelQueryExpiry()
        expiringQuery = query
        queryExpiry = dependencies.schedule(Self.sizeQueryExpiry) { [weak self] in
            guard let self, !self.closed, self.pendingQuery == query else { return }
            self.queryExpiry = nil
            self.expiringQuery = nil
            self.pendingQuery = nil
            Self.log.info("a pane's size query got no answer; it is given up on")
            // Bytes held back for it are passed on by the helper's next read.
            self.answers?.expire(query)
            // A hold that could not ask while it was out asks now.
            self.askSize()
        }
    }

    private func cancelQueryExpiry() {
        queryExpiry?()
        queryExpiry = nil
        expiringQuery = nil
    }

    private func cancelHoldTimers() {
        holdLimit?()
        holdLimit = nil
        requery?()
        requery = nil
    }

    /// Starts the attempt timeout of the current link, replacing any earlier one.
    private func armWatchdog() {
        cancelWatchdog()
        let tag = generation
        watchdogGeneration = tag
        watchdog = dependencies.schedule(Self.attemptTimeout) { [weak self] in
            guard let self, !self.closed, self.watchdogGeneration == tag, self.generation == tag else { return }
            self.attemptTimedOut()
        }
    }

    private func cancelWatchdog() {
        watchdog?()
        watchdog = nil
        watchdogGeneration = nil
    }

    private func cancelTimer() {
        timer?()
        timer = nil
    }

    private func publish() {
        if state != reconnect.state { state = reconnect.state }
    }
}

/// Where every pane's surface is destroyed, and what holds a create back until a main
/// turn queued after the last destroy.
///
/// A create is put on the next main turn; if a destroy ran between that and the turn,
/// it is put on the turn after that destroy instead. So however panes are closed and
/// opened (one closing and another opening in the same turn, or a refusal's destroy
/// landing between an open and its turn), a pane's surface is created in a turn queued
/// after every pane surface destroy before it.
@MainActor
final class ViewerSurfaceGate {
    private let host: any PaneSurfaceHosting
    private let nextTurn: @MainActor (@escaping @MainActor () -> Void) -> Void
    private var destroys = 0

    init(host: any PaneSurfaceHosting,
         nextTurn: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void) {
        self.host = host
        self.nextTurn = nextTurn
    }

    func destroy(_ id: String) {
        host.destroySurface(id: id)
        destroys += 1
    }

    /// Runs `work` on a main turn queued after every destroy made through this gate.
    func afterDestroys(_ work: @escaping @MainActor () -> Void) {
        let seen = destroys
        nextTurn { [weak self] in
            guard let self else { return }
            if destroys == seen { work() } else { afterDestroys(work) }
        }
    }
}

/// The panes that are shown, of this Mac's terminals and of other Macs', keyed by
/// section and session: one today, the one in the main window's pane
/// (`TerminalPaneView`, for a terminal of this Mac and for one of another). The owner
/// of every pane's surface (D3).
///
/// `open` when a pane appears, `close` when it disappears (counted per ref), `closeAll`
/// at quit, before the surface host is freed.
@MainActor
final class TerminalPanes {
    typealias Cancel = TerminalPane.Cancel

    /// Everything a pane is given; the app's are `init(host:helperPath:serverPath:connections:)`'s.
    struct Dependencies {
        var host: any PaneSurfaceHosting
        /// The bundled `wietty-pty`.
        var helperPath: String
        /// A link to the session, nil when its section is gone (for another Mac, the
        /// connection removed from the store). Asked again for every link, so a
        /// connection edited meanwhile is used by the next attempt. A `LocalSocketLink`
        /// for this Mac's terminal and a `RemoteSocketLink` for another's in the app.
        var makeLink: @MainActor (PaneSessionRef) -> (any TerminalStreamLink)?
        /// A bridge listening on a socket of its own, with its first link.
        var makeBridge: @MainActor (any TerminalStreamLink) throws -> any ViewerBridging
        /// A monotonic clock in seconds.
        var now: @MainActor () -> TimeInterval
        /// Runs the work on the main actor after so many seconds, unless cancelled.
        var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Cancel
        /// From any thread to the main actor, asynchronously, in order with `nextTurn`.
        var toMain: @Sendable (@escaping @Sendable @MainActor () -> Void) -> Void
        /// On a later main turn, queued behind everything queued so far.
        var nextTurn: @MainActor (@escaping @MainActor () -> Void) -> Void
    }

    /// Bridge socket sequence numbers, process wide, so that two registries (the tests
    /// build several in the app's own process) never bind the same path. On the main
    /// actor.
    private static var lastSequence = 0

    private let dependencies: Dependencies
    private let gate: ViewerSurfaceGate
    private var panes: [PaneSessionRef: (pane: TerminalPane, opens: Int)] = [:]
    /// Set by `closeAll`; every later `open` is inert.
    private var closedAll = false

    /// A pane whose policy closes the row (`TerminalPanePolicy.closeRequestClosesRow`)
    /// had its surface ask to close while live, its helper still there: the
    /// `close_surface` key binding. Called on the main turn after the request.
    var onCloseRow: (@MainActor (PaneSessionRef) -> Void)?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
        gate = ViewerSurfaceGate(host: dependencies.host, nextTurn: dependencies.nextTurn)
    }

    /// The app's (`Dependencies.app`).
    convenience init(host: GhosttySurfaceHost, helperPath: String, serverPath: String,
                     connections: RemoteConnectionsStore?) {
        self.init(dependencies: .app(host: host, helperPath: helperPath, serverPath: serverPath,
                                     connections: connections))
    }

    /// How many panes are open. For tests.
    var count: Int { panes.count }

    /// The pane of `ref`, made and started if it is not open. Counted: a view that
    /// appears for a ref still open (SwiftUI may run a new view's appear before the old
    /// one's disappear) gets the same pane, and it stays until each open is closed.
    ///
    /// After `closeAll` (quit) nothing opens: a view that appears that late gets a pane
    /// that is closed already, is not kept, makes nothing and whose close is nothing.
    @discardableResult
    func open(_ ref: PaneSessionRef) -> TerminalPane {
        if closedAll {
            let inert = TerminalPane(ref: ref, dependencies: dependencies, gate: gate)
            inert.close()
            return inert
        }
        if let entry = panes[ref] {
            panes[ref] = (entry.pane, entry.opens + 1)
            return entry.pane
        }
        let pane = TerminalPane(ref: ref, dependencies: dependencies, gate: gate)
        panes[ref] = (pane, 1)
        pane.start()
        return pane
    }

    /// The pane of `ref` while it is open.
    func pane(for ref: PaneSessionRef) -> TerminalPane? { panes[ref]?.pane }

    /// Replaces the open pane of `ref` with a new one, keeping its count of opens: the
    /// old pane is closed (its surface destroyed) and the new one makes a surface, a
    /// bridge and a link from nothing. For a pane that was refused, whose surface and
    /// bridge are gone (a helper that went away). Opens `ref` if it is not open; after
    /// `closeAll` it is as inert as `open`.
    @discardableResult
    func reopen(_ ref: PaneSessionRef) -> TerminalPane {
        guard !closedAll, let entry = panes[ref] else { return open(ref) }
        entry.pane.close()
        let pane = TerminalPane(ref: ref, dependencies: dependencies, gate: gate)
        panes[ref] = (pane, entry.opens)
        pane.start()
        return pane
    }

    /// The open pane whose surface is `id`, nil for a surface no pane has (one already
    /// destroyed, or a measurement's).
    func pane(ofSurface id: String) -> TerminalPane? {
        panes.values.first { $0.pane.surfaceId == id }?.pane
    }

    /// How many opens of `ref` are not closed yet. For tests.
    func opens(of ref: PaneSessionRef) -> Int { panes[ref]?.opens ?? 0 }

    /// One close for one `open`: the pane is closed (and forgotten, so a later `open`
    /// makes a new one) when its last open is closed. Nothing to do for one that is
    /// not open.
    func close(_ ref: PaneSessionRef) {
        guard let entry = panes[ref] else { return }
        if entry.opens > 1 {
            panes[ref] = (entry.pane, entry.opens - 1)
        } else {
            panes[ref] = nil
            entry.pane.close()
        }
    }

    /// Closes every pane, whatever its count, and refuses every later `open`. For quit.
    func closeAll() {
        closedAll = true
        let all = panes.values.map(\.pane)
        panes = [:]
        for pane in all { pane.close() }
    }

    /// libghostty asked to close surface `id` (`GhosttySurfaceHost.onSurfaceCloseRequested`,
    /// for every surface). `processAlive` is libghostty's: false when the surface's
    /// child exited, which on this substrate is the helper ending. That request closes
    /// no row and is the pane's helper gone (`TerminalPane.childExited`), which matters
    /// for a helper that exits before it connects: the bridge reports only a helper it
    /// accepted, so without this the pane would retry links no helper carries, with no
    /// Reconnect and no rebuild. libghostty sends that request with the next key typed
    /// into the dead surface, not when the child exits, so it is that key that fails
    /// such a pane. One with the child alive is the `close_surface`
    /// binding: decided on the next main turn, so a helper's end already on its way to
    /// the main actor lands first, and `onCloseRow` is then called once for a pane
    /// whose policy closes the row and which is live. Nothing for any other surface.
    func closeRequested(surface id: String, processAlive: Bool) {
        guard let pane = pane(ofSurface: id) else { return }
        guard processAlive else {
            pane.childExited()
            return
        }
        dependencies.nextTurn { [weak self, weak pane] in
            guard let self, let pane, self.panes[pane.ref]?.pane === pane,
                  pane.surfaceId == id, pane.takeCloseRequest() else { return }
            self.onCloseRow?(pane.ref)
        }
    }

    /// `'<helper>' '<socket>'`: each path in single quotes, an embedded single quote
    /// written `'\''`.
    ///
    /// libghostty hands a surface's `command` to a shell: measured, it runs
    /// `/usr/bin/login -flp <user> /bin/bash --noprofile --norc -c "exec -l <command>"`.
    /// So an unquoted path with a space, such as an app installed as
    /// `/Applications/Wietty 2.app`, would become two words and the helper would be
    /// told the wrong socket. Single quotes make every byte but the quote itself
    /// literal in a POSIX shell, so the surface runs exactly one executable with
    /// exactly one argument (`GhosttyVtCoexistenceTests` checks it on a real surface).
    nonisolated static func command(helper: String, socket: String) -> String {
        quoted(helper) + " " + quoted(socket)
    }

    nonisolated static func quoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The next bridge socket sequence number. Also taken by tests that build a bridge
    /// of their own, which binds in the same directory under the same pid.
    static func nextSequence() -> Int {
        lastSequence += 1
        return lastSequence
    }
}

extension TerminalPanes.Dependencies {
    /// The app's: `host`'s surfaces, `wietty-pty` at `helperPath`, each link of this
    /// Mac's terminal a `LocalSocketLink` to the `LocalStreamServer` at `serverPath`
    /// and each of another Mac's a `RemoteSocketLink` to the connection `connections`
    /// holds then (none without a store), each bridge a `TerminalBridge` on a socket of
    /// its own, the main queue and the system's uptime.
    @MainActor
    static func app(host: any PaneSurfaceHosting, helperPath: String, serverPath: String,
                    connections: RemoteConnectionsStore?) -> Self {
        Self(
            host: host,
            helperPath: helperPath,
            makeLink: { [weak connections] ref in
                switch ref.source {
                case .local:
                    return LocalSocketLink(path: serverPath, session: ref.session)
                case .connection(let id):
                    guard let connection = connections?.connections.first(where: { $0.id == id }) else {
                        return nil
                    }
                    return RemoteSocketLink(connection: connection, session: ref.session)
                }
            },
            makeBridge: { link in
                try TerminalBridge(helperSocketPath: LocalSocketPaths.bridge(TerminalPanes.nextSequence()),
                                   link: link)
            },
            now: { ProcessInfo.processInfo.systemUptime },
            schedule: { delay, work in
                let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                return { item.cancel() }
            },
            toMain: { work in DispatchQueue.main.async { MainActor.assumeIsolated { work() } } },
            nextTurn: { work in DispatchQueue.main.async { MainActor.assumeIsolated { work() } } })
    }
}
