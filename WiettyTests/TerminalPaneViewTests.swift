import Foundation
import AppKit
import SwiftUI
import Testing
import WiettyShared
@testable import Wietty

/// The connection every row of another Mac in these tests lives on.
private let otherMac = UUID()

/// Both sources, for a behaviour they share.
private let sources: [SectionSource] = [.local, .connection(otherMac)]

/// What the main window's pane draws for the selected row, of this Mac or of another
/// (`TerminalPaneContent`): the surface with or without the bar, the stopped screen at
/// once or held back, nothing while this window acts on the row, a refusal, and the
/// placeholder. A behaviour both sources share is one test with both as arguments.
@MainActor
@Suite struct TerminalPaneViewTests {
    private let selected = UUID()
    private let other = UUID()

    private func row(session: String, kind: String = RowKind.terminal, running: Bool = true,
                     jobName: String? = nil) -> TerminalRow {
        TerminalRow(id: selected, session: session, label: "zsh", kind: kind, running: running,
                    exited: !running, needsAttention: false, jobName: jobName)
    }

    /// A row whose terminal ended: the serving Mac sends it with the empty job name.
    private func endedRow(session: String) -> TerminalRow {
        row(session: session, running: false, jobName: "")
    }

    /// A state with the selected row, when there is one, among others.
    private func state(of row: TerminalRow?) -> [Workspace] {
        let neighbour = TerminalRow(id: other, session: "other", label: "zsh", kind: RowKind.terminal,
                                    running: true, exited: false, needsAttention: false)
        return [Workspace(id: UUID(), name: "api", terminals: [neighbour, row].compactMap { $0 })]
    }

    /// What the pane draws, put together as the view does it: the row looked up in
    /// `workspaces`, and the session it shows resolved from that and `last`.
    private func drawn(_ source: SectionSource, in workspaces: [Workspace], last: String? = nil,
                       exited: Bool = false, acting: Bool = false,
                       pane: RemoteReconnectPolicy.State? = nil,
                       setupError: String? = nil) -> TerminalPaneContent {
        TerminalPaneContent.resolve(setupError: setupError, row: RowAddress(source: source, terminal: selected),
                                    state: SelectedRow.find(selected, in: workspaces)?.row,
                                    lastSession: last, exited: exited, acting: acting, pane: pane,
                                    sectionConnected: true)
    }

    private func drawn(_ source: SectionSource, row: TerminalRow?, last: String? = nil,
                       exited: Bool = false, acting: Bool = false,
                       pane: RemoteReconnectPolicy.State? = nil) -> TerminalPaneContent {
        drawn(source, in: state(of: row), last: last, exited: exited, acting: acting, pane: pane)
    }

    /// The stopped screen of a pane whose session ended, as the source's policy draws
    /// it: held back or at once (`aRemoteRowsEndedPaneIsStoppedAtOnceAndALocalOneIsHeldBack`).
    private func endedScreen(_ source: SectionSource, isAgent: Bool = false,
                             canRestart: Bool) -> TerminalPaneContent {
        TerminalPanePolicy.of(source).holdsBackStoppedScreen
            ? .ended(isAgent: isAgent, canRestart: canRestart) : .stopped(isAgent: isAgent, canRestart: canRestart)
    }

    // MARK: Which session the pane shows

    /// A row with a session shows that session: its pane, with no bar while it is
    /// made, and never the placeholder whether or not a surface exists yet.
    @Test(arguments: sources)
    func aRowWithASessionShowsThatSession(source: SectionSource) {
        #expect(TerminalPaneContent.session(state: row(session: "s1"), lastSession: nil) == "s1")
        #expect(TerminalPaneContent.session(state: row(session: "new"), lastSession: "old") == "new")
        #expect(drawn(source, row: row(session: "s1")) == .surface(bar: nil))
    }

    /// A restart, by this Mac, another client or MCP, gives the row a new session in
    /// the next state. The selection has not changed, and the pane is on the new
    /// session in the draw that state causes, before anything else has read it.
    @Test(arguments: sources)
    func thePaneFollowsTheRowToItsNewSessionAcrossARestart(source: SectionSource) {
        var track = SelectedRowTrack()
        #expect(track.saw(state(of: row(session: "old")), connected: true, row: selected) == .keep)
        #expect(TerminalPaneContent.session(state: row(session: "old"), lastSession: track.session) == "old")
        // The state after the restart.
        #expect(TerminalPaneContent.session(state: row(session: "new"), lastSession: track.session) == "new")
        #expect(drawn(source, row: row(session: "new"), last: track.session) == .surface(bar: nil))
        #expect(track.saw(state(of: row(session: "new")), connected: true, row: selected) == .keep)
        // And after a second one.
        #expect(TerminalPaneContent.session(state: row(session: "newer"), lastSession: track.session) == "newer")
    }

    /// A state between the two sessions, with the row carrying none, does not lose
    /// the row: the stopped screen with Restart, until the row has one.
    @Test(arguments: sources)
    func aRowBetweenTwoSessionsShowsTheStoppedScreenAndThenItsNewSession(source: SectionSource) {
        var track = SelectedRowTrack()
        _ = track.saw(state(of: row(session: "old")), connected: true, row: selected)
        #expect(drawn(source, row: row(session: ""), last: track.session)
                == .stopped(isAgent: false, canRestart: true))
        #expect(track.saw(state(of: row(session: "")), connected: true, row: selected) == .keep)
        #expect(drawn(source, row: row(session: "new"), last: track.session) == .surface(bar: nil))
    }

    /// A row with no session has nothing to attach to: the stopped screen at once,
    /// whose Restart starts it (a restart names the row). Also when it had a session
    /// before: that one is over.
    @Test(arguments: sources)
    func aRowWithNoSessionShowsTheStoppedScreenWithRestart(source: SectionSource) {
        #expect(TerminalPaneContent.session(state: row(session: ""), lastSession: "old") == nil)
        for last in [nil, "old"] as [String?] {
            #expect(drawn(source, row: row(session: "", running: false), last: last)
                    == .stopped(isAgent: false, canRestart: true))
        }
    }

    /// A row no state has (closed a moment ago, or its connection's store replaced by
    /// an edit and holding nothing yet) keeps the pane on the session it last had.
    @Test(arguments: sources)
    func aRowNoStateHasShowsTheSessionItLastHad(source: SectionSource) {
        #expect(TerminalPaneContent.session(state: nil, lastSession: "last") == "last")
        #expect(drawn(source, row: nil, last: "last") == .surface(bar: nil))
        // Its stopped screen, should its pane end, has no Restart: nothing can name it.
        #expect(drawn(source, row: nil, last: "last", pane: .ended) == endedScreen(source, canRestart: false))
    }

    /// A row no state has carried and that had no session: nothing to show, so the
    /// stopped screen with the terminal wording and no Restart. Held back for a row of
    /// this Mac, which is one that was just closed and whose selection moves with the
    /// next reading; at once for a row of another Mac.
    @Test(arguments: sources)
    func aRowNothingIsKnownOfShowsTheStoppedScreenWithNoRestart(source: SectionSource) {
        for last in [nil, ""] as [String?] {
            #expect(TerminalPaneContent.session(state: nil, lastSession: last) == nil)
            let content = drawn(source, row: nil, last: last)
            switch source {
            case .local: #expect(content == .ended(isAgent: false, canRestart: false))
            case .connection: #expect(content == .stopped(isAgent: false, canRestart: false))
            }
        }
    }

    // MARK: The stopped screen

    /// Issue #70. A terminal of this Mac that has exited still has its model, but a
    /// surface could show only libghostty's "Process exited" line: the stopped screen,
    /// at once, also while this window's own restart of it is awaited.
    @Test func anExitedTerminalIsStoppedAtOnce() {
        for acting in [false, true] {
            #expect(drawn(.local, row: row(session: "s1"), last: "s1", exited: true, acting: acting)
                    == .stopped(isAgent: false, canRestart: true))
        }
    }

    /// The stopped screen is worded by the kind of its row, and a row that is there can
    /// be restarted. A row no state has has no kind to word it by, for a row of this
    /// Mac as for one of another: it is a terminal's screen, with no Restart.
    @Test(arguments: sources)
    func theStoppedScreenIsWordedByItsRowAndOffersRestart(source: SectionSource) {
        let agent = row(session: "", kind: RowKind.claude)
        #expect(drawn(source, row: agent) == .stopped(isAgent: true, canRestart: true))
        #expect(drawn(source, row: row(session: "")) == .stopped(isAgent: false, canRestart: true))
        #expect(drawn(source, in: state(of: row(session: "s1")), pane: .ended)
                == endedScreen(source, isAgent: false, canRestart: true))
        #expect(drawn(source, in: state(of: row(session: "s1", kind: RowKind.claude)), pane: .ended)
                == endedScreen(source, isAgent: true, canRestart: true))
        // No state has the row: the session it last had, and none at all.
        #expect(drawn(source, in: state(of: nil), last: "last", pane: .ended)
                == endedScreen(source, isAgent: false, canRestart: false))
        #expect(drawn(source, in: state(of: nil)) == endedScreen(source, isAgent: false, canRestart: false))
    }

    /// The stopped screen is the one view the pane draws for every source, worded by
    /// the kind of row, with Restart.
    @Test func theStoppedScreenSaysWhatStoppedByTheKindOfRow() {
        #expect(TerminalStoppedView.title(isAgent: false) == "Terminal stopped")
        #expect(TerminalStoppedView.description(isAgent: false) == "The process has exited.")
        #expect(TerminalStoppedView.title(isAgent: true) == "Agent stopped")
        #expect(TerminalStoppedView.description(isAgent: true) == "The agent has exited.")
        #expect(TerminalStoppedView.restartTitle == "Restart")
    }

    /// The session's pane was told its session ended: a restart or a close by another
    /// client or by MCP on its way, or a restart that closed the session and could not
    /// open the next. A row of another Mac draws the stopped screen at once, as it
    /// always has. A row of this Mac holds it back for `TerminalPaneView.endedDelay`
    /// (the state that settles it crosses the local socket long before, so in transit
    /// it is never seen, and at rest it is there), and draws nothing while this
    /// window's own action on the row is awaited, whose Restart the section would
    /// refuse. Neither has a bar.
    @Test func aRemoteRowsEndedPaneIsStoppedAtOnceAndALocalOneIsHeldBack() {
        let ended = row(session: "old")
        #expect(drawn(.connection(otherMac), row: ended, last: "old", pane: .ended)
                == .stopped(isAgent: false, canRestart: true))
        #expect(drawn(.connection(otherMac), row: ended, last: "old", acting: true, pane: .ended)
                == .stopped(isAgent: false, canRestart: true))
        #expect(drawn(.local, row: ended, last: "old", pane: .ended)
                == .ended(isAgent: false, canRestart: true))
        #expect(drawn(.local, row: ended, last: "old", acting: true, pane: .ended) == .transit)
        #expect(TerminalPaneView.endedDelay == .milliseconds(250))
    }

    // MARK: Nothing, and the placeholder

    /// Everything the window can know of a selected row.
    private struct Known: CustomStringConvertible {
        var row: TerminalRow?
        var last: String?
        var acting: Bool
        var exited: Bool
        var pane: RemoteReconnectPolicy.State?
        var description: String {
            "row \(row?.session ?? "none") last \(last ?? "none") acting \(acting) exited \(exited) "
                + "pane \(pane.map { "\($0)" } ?? "none")"
        }
    }

    private var everything: [Known] {
        var all: [Known] = []
        let panes: [RemoteReconnectPolicy.State?] = [nil, .connecting, .live, .reconnecting, .waiting,
                                                     .ended, .refused("no")]
        for row in [row(session: "s1"), row(session: ""), nil] as [TerminalRow?] {
            for last in ["s1", "before", nil] as [String?] {
                for acting in [true, false] {
                    for exited in [true, false] {
                        for pane in panes {
                            all.append(Known(row: row, last: last, acting: acting, exited: exited, pane: pane))
                        }
                    }
                }
            }
        }
        return all
    }

    private func drawn(_ source: SectionSource, _ known: Known) -> TerminalPaneContent {
        drawn(source, row: known.row, last: known.last, exited: known.exited, acting: known.acting,
              pane: known.pane)
    }

    /// A selected row never draws the placeholder, whatever else is true of it: the
    /// placeholder says that nothing is selected.
    @Test(arguments: sources)
    func aSelectedRowNeverDrawsThePlaceholder(source: SectionSource) {
        for known in everything {
            #expect(drawn(source, known) != .empty, "\(known)")
        }
    }

    /// At rest, which is with no action of this window awaited on the row, a selected
    /// row never draws nothing.
    @Test(arguments: sources)
    func atRestASelectedRowNeverDrawsNothing(source: SectionSource) {
        for known in everything where !known.acting {
            #expect(drawn(source, known) != .transit, "\(known)")
        }
    }

    /// The only thing that draws nothing is this window's own action on a selected row
    /// of this Mac that has nothing to show, or whose pane's session ended. A row of
    /// another Mac never does. A terminal stays on screen while its row is acted on.
    @Test(arguments: sources)
    func onlyAnActionOnTheSelectedRowDrawsNothing(source: SectionSource) {
        for known in everything where drawn(source, known) == .transit {
            #expect(source == .local, "\(known)")
            #expect(known.acting, "\(known)")
            // With a session: its pane's session ended, and the state does not say it
            // exited. With none, there is nothing to have exited.
            let session = TerminalPaneContent.session(state: known.row, lastSession: known.last)
            #expect(session == nil || (known.pane == .ended && !known.exited), "\(known)")
        }
        #expect(drawn(source, row: row(session: "s1"), last: "s1", acting: true, pane: .live)
                == .surface(bar: nil))
    }

    /// The start of a row of this Mac from this window: the row has no session yet and
    /// the action on it is awaited. The state that settles it comes before the answer,
    /// so the pane draws nothing meanwhile: no placeholder and no stopped screen. A row
    /// of another Mac is started by its activation before it is selected, and keeps
    /// the stopped screen, its Restart held by the busy section.
    @Test func whileThisWindowsOwnActionOnTheRowIsAwaitedThePaneDrawsNothing() {
        #expect(drawn(.local, row: row(session: ""), acting: true) == .transit)
        #expect(drawn(.local, row: nil, acting: true) == .transit)
        #expect(drawn(.local, row: row(session: "old"), last: "old", acting: true) == .surface(bar: nil))
        #expect(drawn(.connection(otherMac), row: row(session: ""), acting: true)
                == .stopped(isAgent: false, canRestart: true))
    }

    /// What the window knows, turned into the pane's input as the view does it
    /// (`TerminalPaneInputs.make`), with this window's action for `actingOn`.
    private func inputs(_ source: SectionSource, row: TerminalRow?, last: String? = nil,
                        actingOn: UUID?) -> TerminalPaneInputs {
        TerminalPaneInputs.make(setupError: nil, row: RowAddress(source: source, terminal: selected),
                                workspaces: state(of: row), lastSession: last, actingOn: actingOn,
                                connected: true)
    }

    /// A row of this Mac whose state row has `ended` (its terminal is gone): the stopped
    /// screen at once, and no pane opens. The state says it, not the core.
    @Test func aLocalRowWhoseStateRowEndedIsStopped() {
        let ended = inputs(.local, row: endedRow(session: "s1"), last: "s1", actingOn: nil)
        #expect(ended.exited)
        #expect(ended.opens == nil)
        for pane in [nil, .live, .ended] as [RemoteReconnectPolicy.State?] {
            #expect(ended.content(pane: pane) == .stopped(isAgent: false, canRestart: true))
        }
    }

    /// `exited` on the wire is not the end of the terminal: an agent that quit back to
    /// its shell is `exited` with a job name (the shell), and its terminal lives. The
    /// pane shows the surface, not the stopped screen.
    @Test func aLocalRowExitedBackToItsShellShowsTheSurface() {
        let atShell = row(session: "s1", kind: RowKind.claude, running: false, jobName: "zsh")
        #expect(atShell.exited)
        let inputs = inputs(.local, row: atShell, last: "s1", actingOn: nil)
        #expect(!inputs.exited)
        #expect(inputs.opens == PaneSessionRef(source: .local, session: "s1"))
        #expect(inputs.content(pane: .live) == .surface(bar: nil))
    }

    /// A session no row of the state has (the row left, the pane still on the session
    /// it last had) is not taken for ended: nothing says it is.
    @Test func aLocalSessionNoRowHasIsNotStopped() {
        let gone = inputs(.local, row: nil, last: "s1", actingOn: nil)
        #expect(!gone.exited)
        #expect(gone.opens == PaneSessionRef(source: .local, session: "s1"))
        #expect(gone.content(pane: .live) == .surface(bar: nil))
    }

    /// A row of another Mac is never `exited` here, also with the empty job name: its
    /// pane learns the end from its link, and draws the stopped screen at once then.
    @Test func aRowOfAnotherMacIsNeverExitedByItsState() {
        let ended = inputs(.connection(otherMac), row: endedRow(session: "s1"), last: "s1", actingOn: nil)
        #expect(!ended.exited)
        #expect(ended.opens == PaneSessionRef(source: .connection(otherMac), session: "s1"))
    }

    /// An awaited action on another row, or one that is for no row (an open, a tap
    /// elsewhere, a tapped notification), takes nothing off the screen: a stopped
    /// screen at rest stays, and so does the held back screen of a pane whose session
    /// ended. Only an action on the selected row itself is `acting`.
    @Test(arguments: sources)
    func anActionOnAnotherRowLeavesAStoppedScreenWhereItIs(source: SectionSource) {
        for actingOn in [other, nil] as [UUID?] {
            let noSession = inputs(source, row: row(session: ""), actingOn: actingOn)
            #expect(!noSession.acting)
            #expect(noSession.content(pane: nil) == .stopped(isAgent: false, canRestart: true))
            let ended = inputs(source, row: row(session: "s1"), last: "s1", actingOn: actingOn)
            #expect(ended.content(pane: .ended) == endedScreen(source, canRestart: true))
            let exited = inputs(.local, row: endedRow(session: "s1"), last: "s1", actingOn: actingOn)
            #expect(exited.content(pane: nil) == .stopped(isAgent: false, canRestart: true))
        }
        // The selected row itself is acted on.
        let acted = inputs(source, row: row(session: ""), actingOn: selected)
        #expect(acted.acting)
        #expect(acted.content(pane: nil) == (TerminalPanePolicy.of(source).holdsBackStoppedScreen
            ? .transit : .stopped(isAgent: false, canRestart: true)))
    }

    /// Which session's pane the view opens: the session the row shows, for its source,
    /// and none for a session that exited (the stopped screen replaces it), a row with
    /// nothing to show, no selection, or a setup error.
    @Test(arguments: sources)
    func thePaneOfTheShownSessionOpensUnlessItExited(source: SectionSource) {
        let shown = inputs(source, row: row(session: "s1"), actingOn: nil)
        #expect(shown.session == "s1")
        #expect(shown.opens == PaneSessionRef(source: source, session: "s1"))
        #expect(!shown.exited)
        // A row no state has: the session it last had.
        #expect(inputs(source, row: nil, last: "last", actingOn: nil).opens
                == PaneSessionRef(source: source, session: "last"))
        // A session that ended, which only a row of this Mac is told by its state.
        let exited = inputs(source, row: endedRow(session: "s1"), actingOn: nil)
        #expect(exited.exited == (source == .local))
        #expect(exited.opens == (source == .local ? nil : PaneSessionRef(source: source, session: "s1")))
        #expect(inputs(source, row: row(session: ""), last: "old", actingOn: nil).opens == nil)
        #expect(inputs(source, row: nil, actingOn: nil).opens == nil)
        #expect(TerminalPaneInputs.make(setupError: "no libghostty",
                                        row: RowAddress(source: source, terminal: selected),
                                        workspaces: state(of: row(session: "s1")), lastSession: nil,
                                        actingOn: nil, connected: true).opens == nil)
        let none = TerminalPaneInputs.make(setupError: nil, row: nil, workspaces: state(of: endedRow(session: "s1")),
                                           lastSession: "s1", actingOn: selected, connected: true)
        #expect(none.opens == nil)
        #expect(!none.acting)
        #expect(none.content(pane: nil) == .empty)
    }

    /// Nothing selected is the placeholder, whatever the section is doing.
    @Test func nothingSelectedIsThePlaceholderWhateverElseIsTrue() {
        for pane in [nil, .live, .ended] as [RemoteReconnectPolicy.State?] {
            #expect(TerminalPaneContent.resolve(setupError: nil, row: nil, state: row(session: "s1"),
                                                lastSession: "s1", exited: true, acting: true,
                                                    pane: pane,
                                                sectionConnected: true) == .empty)
        }
    }

    /// A row of this Mac while its store is not connected: the state it is drawn from is
    /// the last one of a server that may be gone.
    @Test func aRowOfThisMacWithNoServerSaysSo() {
        let local = RowAddress(source: .local, terminal: selected)
        #expect(TerminalPaneContent.resolve(setupError: nil, row: local, state: row(session: "s1"),
                                            lastSession: nil, exited: false, acting: false,
                                            pane: .reconnecting,
                                                sectionConnected: false) == .serverGone)
        // Also a row that would draw its stopped screen: the state it is drawn from is stale.
        #expect(TerminalPaneContent.resolve(setupError: nil, row: local, state: row(session: "s1"),
                                            lastSession: nil, exited: true, acting: false,
                                            pane: nil, sectionConnected: false) == .serverGone)
    }

    @Test func theSetupErrorAndNoSelectionStillWin() {
        let local = RowAddress(source: .local, terminal: selected)
        #expect(TerminalPaneContent.resolve(setupError: "broken", row: local,
            state: row(session: "s1"),
                                            lastSession: nil, exited: false, acting: false,
                                            pane: nil, sectionConnected: false)
                                                == .unavailable("broken"))
        #expect(TerminalPaneContent.resolve(setupError: nil, row: nil, state: nil, lastSession: nil,
                                            exited: false, acting: false, pane: nil,
                                            sectionConnected: false) == .empty)
    }

    /// Through the view's own composition: a local row of a store that is not connected
    /// still opens its pane (the link goes on underneath) and draws `serverGone`.
    @Test func aLocalRowOfAStoreThatIsNotConnectedKeepsItsPaneAndDrawsServerGone() {
        let inputs = TerminalPaneInputs.make(
            setupError: nil, row: RowAddress(source: .local, terminal: selected),
            workspaces: state(of: row(session: "s1")), lastSession: nil, actingOn: nil,
            connected: false)
        #expect(inputs.opens != nil)
        #expect(inputs.content(pane: .live) == .serverGone)
    }

    @Test func aRowOfAnotherMacIsDrawnAsBefore() {
        let remote = RowAddress(source: .connection(otherMac), terminal: selected)
        #expect(TerminalPaneContent.resolve(setupError: nil, row: remote, state: row(session: "s1"),
                                            lastSession: nil, exited: false, acting: false,
                                            pane: .reconnecting, sectionConnected: false)
                == .surface(bar: .reconnecting))
    }

    /// The setup error wins over the selection and over every state of the row. A
    /// stack that could not be built has no surfaces at all, so without this the user
    /// would be told "no terminal selected", or offered a restart, about a substrate
    /// that cannot open one.
    @Test(arguments: sources)
    func aSetupErrorWinsOverEverything(source: SectionSource) {
        for known in everything {
            #expect(drawn(source, in: state(of: known.row), last: known.last, exited: known.exited,
                          acting: known.acting, pane: known.pane, setupError: "no libghostty")
                    == .unavailable("no libghostty"), "\(known)")
        }
        #expect(TerminalPaneContent.resolve(setupError: "no libghostty", row: nil, state: nil, lastSession: nil,
                                            exited: false, acting: false, pane: nil,
                                            sectionConnected: true)
                                                == .unavailable("no libghostty"))
    }

    // MARK: The surface and the bar

    /// While the link is made and while it is live: the surface, with no bar. Before
    /// the registry has handed the view its pane, it is drawn as connecting.
    @Test(arguments: sources)
    func connectingAndLiveShowTheSurfaceWithNoBar(source: SectionSource) {
        for pane in [nil, .connecting, .live] as [RemoteReconnectPolicy.State?] {
            #expect(drawn(source, row: row(session: "s1"), pane: pane) == .surface(bar: nil))
        }
    }

    /// A pane of another Mac that lost its link: the bar over the surface, which fills
    /// the pane exactly as when it is live, so nothing of what fills the pane depends
    /// on the bar. (That the container keeps the pane's whole size is measured by the
    /// gated `RemoteSurfaceMeasurementTests.theSwiftUIPaneShowsReconnectsAndEnds`.)
    @Test func aRemotePaneThatLostItsLinkShowsTheBarOverTheSurface() {
        let remote = SectionSource.connection(otherMac)
        #expect(drawn(remote, row: row(session: "s1"), pane: .reconnecting)
                == .surface(bar: PaneBar(text: "Connection lost. Reconnecting…", button: "Reconnect now")))
        #expect(drawn(remote, row: row(session: "s1"), pane: .waiting)
                == .surface(bar: PaneBar(text: "Connection lost.", button: "Reconnect")))
    }

    /// A pane of this Mac makes its lost link again with no bar, for as long as it
    /// takes: whatever its state, nothing it draws has one.
    @Test func aLocalPaneNeverShowsTheBar() {
        for known in everything {
            if case let .surface(bar) = drawn(.local, known) { #expect(bar == nil, "\(known)") }
        }
        #expect(drawn(.local, row: row(session: "s1"), pane: .reconnecting) == .surface(bar: nil))
        #expect(drawn(.local, row: row(session: "s1"), pane: .waiting) == .surface(bar: nil))
    }

    /// Only a lost link has a bar. Every other state has none.
    @Test(arguments: sources)
    func onlyALostLinkHasABar(source: SectionSource) {
        for known in everything {
            guard case let .surface(bar?) = drawn(source, known) else { continue }
            #expect(bar == .reconnecting || bar == .waiting, "\(known)")
            #expect(known.pane == .reconnecting || known.pane == .waiting, "\(known)")
        }
    }

    // MARK: A refusal

    /// A refused pane fills the pane with its message, with no bar, whichever text the
    /// owner set. Whether it offers Reconnect is its policy's.
    @Test(arguments: sources)
    func everyRefusalTextTheOwnerSetsIsShownAsItIs(source: SectionSource) {
        for message in ["The other Mac refused the connection.",
                        RemoteReconnectPolicy.tooOldText,
                        RemoteReconnectPolicy.connectionRemovedText,
                        TerminalPane.surfaceFailedText,
                        TerminalPane.helperGoneText] {
            #expect(drawn(source, row: row(session: "s1"), pane: .refused(message)) == .refused(message))
        }
        #expect(TerminalPaneContent.refusedTitle == "Cannot show this terminal")
        #expect(TerminalPaneContent.reconnectTitle == "Reconnect")
        #expect(TerminalPanePolicy.of(.local).reopensRefused)
        #expect(!TerminalPanePolicy.of(.connection(otherMac)).reopensRefused)
    }
}

/// The pane of one session (`PaneSessionModel`): opened while shown, its surface while
/// its link is made or live, what it draws once the link ended or was refused, the
/// Reconnect that makes a refused pane again, and the one rebuild of a pane whose
/// helper went.
@MainActor
@Suite struct PaneSessionModelTests {
    /// A model on panes whose every link is a new `HandEndedLink`, shown, with its
    /// surface made.
    @MainActor
    private final class Rig {
        let host = PlainPaneHost()
        let bridges = PlainBridges()
        private(set) var links: [HandEndedLink] = []
        var link: HandEndedLink { links.last! }
        private(set) var panes: TerminalPanes!
        private(set) var model: PaneSessionModel!

        init(source: SectionSource = .local) async {
            panes = TerminalPanes.plain(host: host, bridges: bridges) { [unowned self] _ in
                let link = HandEndedLink()
                links.append(link)
                return link
            }
            model = PaneSessionModel(panes: panes, ref: PaneSessionRef(source: source, session: "s1"))
            model.appear()
            await controlUntil("the pane's surface") { self.model.pane?.surfaceId != nil }
        }

        /// What the view draws for a row the state has with this session.
        func drawn(acting: Bool = false) -> TerminalPaneContent {
            let address = RowAddress(source: model.ref.source, terminal: UUID())
            let row = TerminalRow(id: address.terminal, session: "s1", label: "zsh", kind: RowKind.terminal,
                                  running: true, exited: false, needsAttention: false)
            return model.drawn(.resolve(setupError: nil, row: address, state: row, lastSession: nil,
                                        exited: false, acting: acting, pane: model.pane?.state,
                                        sectionConnected: true))
        }
    }

    @Test(arguments: sources)
    func aShownPaneDrawsItsSurface(source: SectionSource) async {
        let rig = await Rig(source: source)
        let model = rig.model!
        #expect(model.pane?.ref == PaneSessionRef(source: source, session: "s1"))
        #expect(rig.drawn() == .surface(bar: nil))
        #expect(model.surfaceView != nil)
        model.disappear()
        #expect(rig.panes.count == 0)
        await controlUntil("the surface destroyed") { rig.host.destroyed.count == 1 }
    }

    /// The session of a pane of this Mac ended: the held back stopped screen with
    /// Restart, and nothing while this window acts on the row. A live pane draws its
    /// surface while acted on, as before.
    @Test func anEndedLinkDrawsTheHeldBackStoppedScreenWithRestart() async {
        let rig = await Rig()
        let model = rig.model!
        #expect(rig.drawn(acting: true) == .surface(bar: nil))
        rig.link.end(.sessionEnded)
        await controlUntil("the pane told the session ended") { model.pane?.state == .ended }
        model.update()
        #expect(rig.drawn() == .ended(isAgent: false, canRestart: true))
        #expect(rig.drawn(acting: true) == .transit)
        model.disappear()
        #expect(rig.panes.count == 0)
    }

    /// A link the server refused: its message, at once, never "The process has
    /// exited", since the session has not ended. Reconnect makes the pane again from
    /// nothing: a new surface, bridge and link.
    @Test func aRefusedLinkDrawsItsMessageWithAReconnectThatMakesThePaneAgain() async {
        let rig = await Rig()
        let model = rig.model!
        let message = "this Wietty serves as many panes as it can"
        rig.link.end(.refused(code: "busy", message: message))
        await controlUntil("the pane refused") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update()
        #expect(rig.drawn() == .refused(message))
        #expect(rig.links.count == 1)
        // Not by itself: only a helper that went away is made again unasked.
        await Task { @MainActor in }.value
        #expect(rig.links.count == 1)

        model.reconnect()
        await controlUntil("a new surface") { model.pane?.surfaceId != nil }
        #expect(rig.links.count == 2)
        #expect(rig.bridges.all.count == 2)
        #expect(rig.host.created.count == 2)
        #expect(rig.drawn() == .surface(bar: nil))
        #expect(rig.panes.count == 1)
        #expect(rig.panes.opens(of: model.ref) == 1)
        model.disappear()
        #expect(rig.panes.count == 0)
    }

    /// The helper of a pane of this Mac went away while the session runs: the pane is
    /// made again once, by itself, on the next turn, drawing nothing meanwhile. If the
    /// helper goes again, the refusal stays with its Reconnect.
    @Test func aHelperThatWentIsMadeAgainOnceByItself() async {
        let rig = await Rig()
        let model = rig.model!
        rig.bridges.all[0].helperWentAway()
        await controlUntil("the pane failed") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update()
        #expect(rig.drawn() == .transit)
        await controlUntil("the pane made again") { rig.bridges.all.count == 2 && model.pane?.surfaceId != nil }
        model.update()
        #expect(rig.drawn() == .surface(bar: nil))
        #expect(rig.host.created.count == 2)

        rig.bridges.all[1].helperWentAway()
        await controlUntil("the pane failed again") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update()
        #expect(rig.drawn() == .refused(TerminalPane.helperGoneText))
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
        #expect(rig.bridges.all.count == 2)
        model.disappear()
    }

    /// A helper that exits before it connects (a crash at start, a socket it cannot
    /// reach) is seen only as libghostty's close request for the exited child. It is
    /// made again once, by itself, as a helper that went after connecting is; if it
    /// exits again, the refusal stays with its Reconnect.
    @Test func aHelperThatExitsBeforeConnectingIsMadeAgainOnceThenRefused() async throws {
        let rig = await Rig()
        let model = rig.model!
        let first = try #require(model.pane?.surfaceId)
        rig.panes.closeRequested(surface: first, processAlive: false)
        await controlUntil("the pane failed") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update()
        #expect(rig.drawn() == .transit)
        await controlUntil("the pane made again") { rig.host.created.count == 2 && model.pane?.surfaceId != nil }
        model.update()
        #expect(rig.drawn() == .surface(bar: nil))

        let second = try #require(model.pane?.surfaceId)
        rig.panes.closeRequested(surface: second, processAlive: false)
        await controlUntil("the pane failed again") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update()
        #expect(rig.drawn() == .refused(TerminalPane.helperGoneText))
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
        #expect(rig.host.created.count == 2)
        model.disappear()
    }

    /// A pane of another Mac whose helper went is refused and stays so: its policy
    /// makes nothing again by itself, as before the panes were one view.
    @Test func aRemotePaneWhoseHelperWentIsNotMadeAgain() async {
        let rig = await Rig(source: .connection(otherMac))
        let model = rig.model!
        rig.bridges.all[0].helperWentAway()
        await controlUntil("the pane failed") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update()
        #expect(rig.drawn() == .refused(TerminalPane.helperGoneText))
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
        #expect(rig.bridges.all.count == 1)
        model.disappear()
    }

    /// The view itself, for a row of this Mac: appearing opens the session's pane, an
    /// ended link starts the held back wait through the view's own `onChange` (nothing
    /// calls the model by hand here), and going closes the pane.
    @Test func theViewOpensItsPaneOnAppearAndClosesItWhenItGoes() async {
        var links: [HandEndedLink] = []
        let panes = TerminalPanes.plain { _ in
            let link = HandEndedLink()
            links.append(link)
            return link
        }
        let terminal = UUID()
        let served = ServedStore()
        await served.connect([Workspace(id: UUID(), name: "demo", terminals: [
            TerminalRow(id: terminal, session: "gt:1", label: "zsh", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false),
        ])])
        defer { served.store.stop() }
        let ref = PaneSessionRef(source: .local, session: "gt:1")
        let timer = ManualHoldTimer()
        let host = NSHostingView(rootView: AnyView(
            TerminalPaneView(panes: panes, setupError: nil, row: .local(terminal), store: served.store,
                             endedTimer: timer.timer)))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        host.layoutSubtreeIfNeeded()
        await controlUntil("the pane opened") {
            host.layoutSubtreeIfNeeded()
            return panes.pane(for: ref)?.surfaceId != nil
        }
        #expect(timer.delays.isEmpty)
        links.last?.end(.sessionEnded)
        await controlUntil("the view started the held back wait") {
            host.layoutSubtreeIfNeeded()
            return timer.delays == [TerminalPaneView.endedDelay]
        }
        // The time passes. What the stopped screen then draws cannot be read from a view
        // hosted in a window never put on screen (SwiftUI builds no accessibility tree
        // for it without an assistive client), so what is asserted is that the wait is
        // the view's one and only one: it fired, it was not withdrawn, and the draws
        // after it start none (a key that moved with each draw would start a new wait).
        timer.fire()
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            await Task { @MainActor in }.value
        }
        #expect(timer.delays == [TerminalPaneView.endedDelay])
        #expect(timer.cancelled == 0)
        #expect(timer.waiting == 0)
        host.rootView = AnyView(Color.clear)
        await controlUntil("the pane closed") {
            host.layoutSubtreeIfNeeded()
            return panes.count == 0
        }
    }
}
