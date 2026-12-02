import Foundation

/// Per session events on the libghostty substrate, to the app's one listener.
///
/// It derives nothing itself: every event is handed to `emit`, and where each
/// comes from is not arbitrary.
///
/// Titles, bells and desktop notifications come from the terminal's own model
/// (`GhosttyVtTerminal`), which reads `OSC 0` and `OSC 2`, BEL, and `OSC 9` and
/// `OSC 777` off the output and reports them through its effects
/// (`TerminalModelEvent`); `GhosttyStack` turns each into its `MonitorEvent` and
/// hops it to the main actor. Not from a surface: a terminal has one model and any
/// number of viewers, so the surface's own reports of the same three are not
/// listened to, which keeps each reported once. The profile's
/// `desktopNotifications` gates the notifications as `desktop-notifications`
/// gated the surface's.
///
/// Program status reports come from `GhosttyService`'s status tap, by the same hop.
///
/// Terminations come from `GhosttyService`, because the child exiting is what a
/// termination is on this substrate and the service is what reaps it. The surface
/// noticing its own child exited is a different event: that is the helper losing
/// its socket, which happens because the terminal ended rather than the other way
/// round.
///
/// Job names are not here at all. They are polled, through
/// `GhosttySubstrate.pollsJobs` and `JobPoll`, because nothing pushes them.
///
/// `@unchecked Sendable` plus a lock, the same shape `ITermMonitor` and
/// `TmuxMonitor` use, rather than `@MainActor` on the type: `SessionMonitoring`
/// refines `Sendable`, and neither a main actor isolated conformance nor an
/// isolated conformance to a `Sendable`-refining protocol is accepted by the
/// compiler. Unlike `TmuxMonitor`, delivery in `emit` is synchronous rather than
/// hopped through a `Task`: every caller is already on the main actor, and
/// synchronous delivery leaves no window in which an event queued before `stop()`
/// can still land after it.
package final class GhosttyMonitor: SessionMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var listener: (@MainActor (MonitorEvent) -> Void)?

    package init() {}

    package func start(onEvent: @escaping @MainActor (MonitorEvent) -> Void) {
        lock.lock()
        listener = onEvent
        lock.unlock()
    }

    package func stop() {
        lock.lock()
        listener = nil
        lock.unlock()
    }

    /// Delivers an event to the listener, if one is started. Everything arrives
    /// here (the model's reports, program status, terminations), so the app has
    /// one listener rather than several.
    @MainActor
    package func emit(_ events: [MonitorEvent]) {
        lock.lock()
        let handler = listener
        lock.unlock()
        guard let handler else { return }
        for event in events { handler(event) }
    }
}
