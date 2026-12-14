import Testing
@testable import Wietty

/// The order of what quitting does. The observer itself (`willTerminate`) is not
/// posted here: the test host is the app, and the notification would tear its own
/// terminals down.
@MainActor
@Suite struct TerminalQuitTeardownTests {
    /// Every pane, of this Mac's terminals and of other Macs', is closed before the
    /// core is stopped, so its surface is destroyed and its link ended before the
    /// terminal it shows is closed. The core's own order (the control channel first)
    /// is `CoreRuntime.stop`'s.
    @Test func thePanesCloseBeforeTheCoreStops() {
        var calls: [String] = []
        TerminalQuitTeardown.run(closePanes: { calls.append("panes") },
                                 stopCore: { calls.append("core") })
        #expect(calls == ["panes", "core"])
    }
}
