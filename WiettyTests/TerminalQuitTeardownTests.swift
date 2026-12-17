import Testing
@testable import Wietty

/// What quitting does. The observer itself (`willTerminate`) is not posted here: the
/// test host is the app, and the notification would tear its own panes down.
@MainActor
@Suite struct TerminalQuitTeardownTests {
    /// Quitting closes every pane, of this Mac's terminals and of other Macs', and
    /// does nothing else: the terminals are the server's and outlive the window.
    @Test func quittingClosesThePanesOnly() {
        var calls: [String] = []
        TerminalQuitTeardown.run(closePanes: { calls.append("panes") })
        #expect(calls == ["panes"])
    }
}
