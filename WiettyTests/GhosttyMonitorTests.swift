import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The app's one listener for per session events on this substrate. Titles, bells
/// and notifications are reported by a terminal's model and terminations by the
/// service, both through `emit` (`GhosttyStackTests` drives them from a real
/// terminal); jobs are polled and deliberately not here.
@MainActor
@Suite struct GhosttyMonitorTests {
    /// The service owns terminations, because the child exiting is what a
    /// termination is and only the service reaps it. The monitor is the app's one
    /// listener, so it has to be the thing that carries the event.
    @Test func anEmittedTerminationReachesTheListener() {
        let monitor = GhosttyMonitor()
        var events: [MonitorEvent] = []
        monitor.start { events.append($0) }
        monitor.emit([.terminated(sessionId: "gt:3")])
        #expect(events == [.terminated(sessionId: "gt:3")])
    }

    /// Stopping must be final. A listener left attached after teardown would
    /// deliver into a store the app has stopped using.
    @Test func stoppingDropsTheListener() {
        let monitor = GhosttyMonitor()
        var events: [MonitorEvent] = []
        monitor.start { events.append($0) }
        monitor.stop()
        monitor.emit([.bell(sessionId: "gt:4")])
        monitor.emit([.terminated(sessionId: "gt:4")])
        #expect(events.isEmpty)
    }

    /// Events arriving before anything is listening are dropped rather than
    /// queued. The monitor is started once, in `ContentView.task`, before any
    /// terminal can exist, so a queue would only ever hold events from a
    /// substrate that had already been torn down.
    ///
    /// Asserted by attaching a listener afterwards: if the bell had been queued,
    /// it would arrive here.
    @Test func eventsBeforeStartAreDropped() {
        let monitor = GhosttyMonitor()
        monitor.emit([.bell(sessionId: "gt:5")])
        var events: [MonitorEvent] = []
        monitor.start { events.append($0) }
        #expect(events.isEmpty)
    }
}
