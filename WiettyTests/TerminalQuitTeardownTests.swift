import Testing
@testable import Wietty

/// The order of what quitting does. The observer itself (`willTerminate`) is not
/// posted here: the test host is the app, and the notification would tear its own
/// terminals down.
@MainActor
@Suite struct TerminalQuitTeardownTests {
    /// Every pane, of this Mac's terminals and of other Macs', is closed before the
    /// stack is shut down, so its surface is destroyed while the surface host is whole.
    @Test func thePanesCloseBeforeTheStackShutsDown() {
        var calls: [String] = []
        TerminalQuitTeardown.run(closePanes: { calls.append("panes") },
                                 shutDownStack: { calls.append("stack") })
        #expect(calls == ["panes", "stack"])
    }

    /// The control channel's server stops first: no client asks anything of
    /// terminals that are being closed.
    @Test func theControlServerStopsBeforeAnythingIsClosed() {
        var calls: [String] = []
        TerminalQuitTeardown.run(stopControl: { calls.append("control") },
                                 closePanes: { calls.append("panes") },
                                 shutDownStack: { calls.append("stack") })
        #expect(calls == ["control", "panes", "stack"])
    }
}
