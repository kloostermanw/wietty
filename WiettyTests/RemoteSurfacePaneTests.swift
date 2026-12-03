import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// What the pane of a terminal on another Mac draws for each state of its owner:
/// whether there is a bar over the surface, what it says, which button it has, and
/// whether the pane shows the surface, the stopped screen or a message.
@Suite struct RemoteSurfacePaneTests {
    typealias Layout = RemotePaneLayout

    @Test func connectingShowsTheSurfaceWithNoBar() {
        let layout = Layout(state: .connecting)
        #expect(layout.bar == nil)
        #expect(layout.content == .surface)
    }

    @Test func liveShowsTheSurfaceWithNoBar() {
        let layout = Layout(state: .live)
        #expect(layout.bar == nil)
        #expect(layout.content == .surface)
    }

    @Test func reconnectingShowsTheBarWithReconnectNowOverTheSurface() {
        let layout = Layout(state: .reconnecting)
        #expect(layout.bar == Layout.Bar(text: "Connection lost. Reconnecting…", button: "Reconnect now"))
        #expect(layout.content == .surface)
    }

    @Test func waitingShowsTheBarWithReconnectOverTheSurface() {
        let layout = Layout(state: .waiting)
        #expect(layout.bar == Layout.Bar(text: "Connection lost.", button: "Reconnect"))
        #expect(layout.content == .surface)
    }

    /// A session that ended on the other Mac looks as one that ended on this Mac
    /// does: the stopped screen in place of the surface, and no bar.
    @Test func endedShowsTheStoppedScreenWithNoBar() {
        let layout = Layout(state: .ended)
        #expect(layout.bar == nil)
        #expect(layout.content == .stopped)
    }

    /// The stopped screen is the one view both panes draw, so its wording is the
    /// local pane's: by the kind of row, with Restart.
    @Test func theStoppedScreenSaysWhatStoppedByTheKindOfRow() {
        #expect(TerminalStoppedView.title(isAgent: false) == "Terminal stopped")
        #expect(TerminalStoppedView.description(isAgent: false) == "The process has exited.")
        #expect(TerminalStoppedView.title(isAgent: true) == "Agent stopped")
        #expect(TerminalStoppedView.description(isAgent: true) == "The agent has exited.")
        #expect(TerminalStoppedView.restartTitle == "Restart")
    }

    @Test func refusedFillsThePaneWithTheMessageAndNoBar() {
        let layout = Layout(state: .refused("The other Mac refused the connection."))
        #expect(layout.bar == nil)
        #expect(layout.content == .refused("The other Mac refused the connection."))
        #expect(Layout.refusedTitle == "Cannot show this terminal")
    }

    @Test @MainActor func everyRefusalTextTheOwnerSetsIsShownAsItIs() {
        for message in [RemoteReconnectPolicy.tooOldText,
                        RemoteReconnectPolicy.connectionRemovedText,
                        TerminalPane.surfaceFailedText,
                        TerminalPane.helperGoneText] {
            #expect(Layout(state: .refused(message)).content == .refused(message))
        }
    }

    /// The bar is drawn over the surface: every state with a bar has the same content
    /// as `live`, so nothing of what fills the pane depends on the bar. (That the
    /// container keeps the pane's whole size is measured by the gated
    /// `RemoteSurfaceMeasurementTests.theSwiftUIPaneShowsReconnectsAndEnds`.)
    @Test func theBarNeverChangesWhatFillsThePane() {
        for state in [RemoteReconnectPolicy.State.reconnecting, .waiting] {
            let layout = Layout(state: state)
            #expect(layout.bar != nil)
            #expect(layout.content == Layout(state: .live).content)
        }
    }

    /// Only a lost link has a bar. Every other state has none.
    @Test func onlyALostLinkHasABar() {
        for state in [RemoteReconnectPolicy.State.connecting, .live, .ended, .refused("no")] {
            #expect(Layout(state: state).bar == nil)
        }
    }

    /// Before the registry has handed the view its pane (the first body, before
    /// `onAppear`), the pane is drawn as connecting: no bar, nothing in the surface's
    /// place yet.
    @Test func noPaneYetIsDrawnAsConnecting() {
        #expect(Layout(state: nil) == Layout(state: .connecting))
    }
}

/// What the pane shows for a selected row of another Mac, from the row as the
/// connection's state has it: this is what follows a row through a restart.
@Suite struct RemoteRowContentTests {
    private let terminal = UUID()

    private func row(session: String, kind: String = RowKind.terminal, running: Bool = true) -> TerminalRow {
        TerminalRow(id: terminal, session: session, label: "zsh", kind: kind, running: running,
                    exited: !running, needsAttention: false)
    }

    /// A state with the row among others, carrying `session`.
    private func state(session: String) -> [Workspace] {
        [Workspace(id: UUID(), name: "api", terminals: [
            TerminalRow(id: UUID(), session: "other", label: "zsh", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false),
            row(session: session),
        ])]
    }

    /// The pane's session as the view resolves it from a state.
    private func shown(in workspaces: [Workspace], last: String? = nil) -> RemoteRowContent {
        .resolve(row: SelectedRow.find(terminal, in: workspaces)?.row, lastSession: last)
    }

    @Test func aRowWithASessionShowsThatSession() {
        #expect(shown(in: state(session: "old")) == .session("old"))
    }

    /// A restart, by this Mac, the other Mac or any other client, gives the row a new
    /// session in the next state. The selection has not changed, and the pane is on
    /// the new session: nothing else has to happen for the pane to follow.
    @Test func thePaneFollowsTheRowToItsNewSessionAcrossARestart() {
        var track = SelectedRowTrack()
        #expect(track.saw(state(session: "old"), connected: true, row: terminal) == .keep)
        #expect(shown(in: state(session: "old"), last: track.session) == .session("old"))

        // The state after the restart.
        #expect(shown(in: state(session: "new"), last: track.session) == .session("new"))
        #expect(track.saw(state(session: "new"), connected: true, row: terminal) == .keep)

        // And after a second one.
        #expect(shown(in: state(session: "newer"), last: track.session) == .session("newer"))
    }

    /// A state between the two sessions, with the row carrying none, does not lose
    /// the row: it shows the stopped screen, with Restart, until the row has one.
    @Test func aRowBetweenTwoSessionsShowsTheStoppedScreenAndThenItsNewSession() {
        var track = SelectedRowTrack()
        _ = track.saw(state(session: "old"), connected: true, row: terminal)
        #expect(shown(in: state(session: ""), last: track.session)
                == .stopped(RemoteStoppedContent(row: row(session: ""))))
        #expect(track.saw(state(session: ""), connected: true, row: terminal) == .keep)
        #expect(shown(in: state(session: "new"), last: track.session) == .session("new"))
    }

    /// A row with no session has nothing to attach to. It gets the stopped screen at
    /// once, and its Restart works: a restart names the row and starts one that has
    /// no session.
    @Test func aRowWithNoSessionShowsTheStoppedScreenWithRestart() {
        let content = RemoteRowContent.resolve(row: row(session: "", running: false), lastSession: nil)
        #expect(content == .stopped(RemoteStoppedContent(row: row(session: "", running: false))))
        #expect(RemoteStoppedContent(row: row(session: "", running: false)).canRestart)
        // Also when it had a session before: that one is over.
        #expect(RemoteRowContent.resolve(row: row(session: ""), lastSession: "old")
                == .stopped(RemoteStoppedContent(row: row(session: ""))))
    }

    /// A row that cannot be looked up (the connection's store was replaced by an
    /// edit and holds nothing yet) keeps the pane on the session it last had.
    @Test func aRowThatCannotBeLookedUpShowsTheSessionItLastHad() {
        #expect(RemoteRowContent.resolve(row: nil, lastSession: "old") == .session("old"))
    }

    /// A row no state has carried, and that had no session: nothing to show, so the
    /// stopped screen with the terminal wording and no Restart.
    @Test func aRowNothingIsKnownOfShowsTheStoppedScreenWithNoRestart() {
        for last in [nil, ""] as [String?] {
            let content = RemoteRowContent.resolve(row: nil, lastSession: last)
            #expect(content == .stopped(RemoteStoppedContent(row: nil)))
        }
        #expect(!RemoteStoppedContent(row: nil).canRestart)
        #expect(!RemoteStoppedContent(row: nil).isAgent)
    }

    /// The stopped screen is worded by the kind of its row, and a row that is there
    /// can be restarted.
    @Test func theStoppedScreenIsWordedByItsRowAndOffersRestart() {
        let agent = RemoteStoppedContent(row: row(session: "sess-a", kind: RowKind.claude))
        #expect(agent.isAgent)
        #expect(agent.canRestart)
        let terminal = RemoteStoppedContent(row: row(session: "sess-t"))
        #expect(!terminal.isAgent)
        #expect(terminal.canRestart)
    }
}
