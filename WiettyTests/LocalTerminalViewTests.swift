import Testing
import AppKit
import SwiftUI
import WiettyShared
@testable import Wietty

/// What the pane draws, and the re-parenting it does to draw it.
///
/// The pane itself needs a Metal device and a window, so what is asserted here is
/// the part that does not: which of the three states a given launch is in, and the
/// view hierarchy surgery that switching rows performs. That surgery is the load
/// bearing property of the whole substrate, and it is testable with plain
/// `NSView`s because `SurfaceContainer` deliberately knows nothing about
/// libghostty.
@MainActor
@Suite struct LocalTerminalViewTests {
    /// A selected row with a session that has not exited is the terminal: its pane
    /// (`LocalSurfacePane`) says the rest, from its link.
    @Test func aSelectedTerminalWithASurfaceShowsIt() {
        #expect(GhosttyPaneState.resolve(setupError: nil, session: "gt:1") == .terminal)
    }

    /// Issue #70. A stopped terminal still has its surface, and showing it left the
    /// user looking at libghostty's "Process exited" line with no way to restart.
    @Test func anExitedTerminalIsStopped() {
        #expect(GhosttyPaneState.resolve(setupError: nil, session: "gt:1", exited: true)
            == .stopped)
    }

    // MARK: What the window passes, and what the pane then draws

    private let selectedRow = UUID()
    private let otherRow = UUID()

    private func state(of row: TerminalRow?) -> [Workspace] {
        let other = TerminalRow(id: otherRow, session: "gt:other", label: "Terminal 2",
                                kind: RowKind.terminal, running: true, exited: false, needsAttention: false)
        return [Workspace(id: UUID(), name: "demo", terminals: [row, other].compactMap { $0 })]
    }

    private func selected(session: String, kind: String = RowKind.terminal) -> TerminalRow {
        TerminalRow(id: selectedRow, session: session, label: "Terminal 1", kind: kind,
                    running: true, exited: false, needsAttention: false)
    }

    /// Everything the window can know of a selected row, put together the way the
    /// window does it (`LocalRowContent.resolve`), and what the pane then draws.
    private struct Known: CustomStringConvertible {
        var row: TerminalRow?
        var last: String?
        var actingOn: UUID?
        var exited: Bool
        var description: String {
            "row \(row?.session ?? "none") last \(last ?? "none") acting \(actingOn != nil) "
                + "exited \(exited)"
        }
    }

    private func drawn(_ known: Known) -> GhosttyPaneState {
        LocalRowContent.resolve(selected: selectedRow, workspaces: state(of: known.row),
                                last: known.last, actingOn: known.actingOn,
                                agentOfSession: { _ in false })
            .state(setupError: nil, exited: known.exited)
    }

    /// Every combination the window can pass for a selected row.
    private var everything: [Known] {
        var all: [Known] = []
        let rows: [TerminalRow?] = [selected(session: "gt:1"), selected(session: ""), nil]
        for row in rows {
            for last in ["gt:1", "gt:before", nil] as [String?] {
                for actingOn in [selectedRow, otherRow, nil] as [UUID?] {
                    for exited in [true, false] {
                        all.append(Known(row: row, last: last, actingOn: actingOn, exited: exited))
                    }
                }
            }
        }
        return all
    }

    /// A selected row never draws the placeholder, whatever else is true of it: the
    /// placeholder says that nothing is selected.
    @Test func aSelectedRowNeverDrawsThePlaceholder() {
        for known in everything {
            #expect(drawn(known) != .empty, "\(known)")
        }
    }

    /// At rest, which is with no action of this window awaited on the row, a
    /// selected row never resolves to the state that draws nothing. An action on
    /// another row, or on none, is rest for this one.
    @Test func atRestASelectedRowNeverDrawsNothing() {
        for known in everything where known.actingOn != selectedRow {
            #expect(drawn(known) != .transit, "\(known)")
        }
    }

    /// And the only thing that draws nothing is this window's own action on the
    /// selected row, for a row that has no session to show.
    @Test func onlyAnActionOnTheSelectedRowDrawsNothing() {
        for known in everything where drawn(known) == .transit {
            #expect(known.actingOn == selectedRow, "\(known)")
            #expect(known.row?.session ?? known.last ?? "" == "", "\(known)")
        }
        // A terminal stays on screen while its row is acted on.
        #expect(drawn(Known(row: selected(session: "gt:1"), last: "gt:1", actingOn: selectedRow,
                            exited: false)) == .terminal)
    }

    // MARK: A selected row, case by case

    /// The start of a row from this window: the row has no session yet and the
    /// action on it is awaited. The state that settles it comes before the answer,
    /// so the pane draws nothing meanwhile: no placeholder and no stopped screen. A
    /// row that still has a session while it is acted on (a restart or a close from
    /// this window) is its terminal: its pane holds the stopped screen back once the
    /// session went (`LocalSurfacePaneTests`), and the state comes before that.
    @Test func whileThisWindowsOwnActionOnTheRowIsAwaitedThePaneDrawsNothing() {
        #expect(drawn(Known(row: selected(session: ""), last: nil, actingOn: selectedRow,
                            exited: false)) == .transit)
        #expect(drawn(Known(row: selected(session: "gt:old"), last: "gt:old", actingOn: selectedRow,
                            exited: false)) == .terminal)
        // A session that had ended is stopped, as at rest.
        #expect(drawn(Known(row: selected(session: "gt:old"), last: "gt:old", actingOn: selectedRow,
                            exited: true)) == .stopped)
    }

    /// An awaited action on another row, or one that is for no row (an open, a tap
    /// elsewhere, a tapped notification), takes nothing off the screen: a stopped
    /// screen that is at rest stays while it runs.
    @Test func anActionOnAnotherRowLeavesAStoppedScreenWhereItIs() {
        for actingOn in [otherRow, nil] as [UUID?] {
            #expect(drawn(Known(row: selected(session: ""), last: nil, actingOn: actingOn,
                                exited: false)) == .stopped)
            #expect(drawn(Known(row: selected(session: "gt:1"), last: "gt:1", actingOn: actingOn,
                                exited: true)) == .stopped)
        }
    }

    /// And when the restart has answered, the state it produced is there: the row's
    /// new session has a surface, and the pane shows it, before the selection has
    /// read the state.
    @Test func afterARestartTheRowsNewSessionIsShown() {
        let content = LocalRowContent.resolve(selected: selectedRow,
                                              workspaces: state(of: selected(session: "gt:new")),
                                              last: "gt:old", actingOn: nil, agentOfSession: { _ in false })
        #expect(content.session == "gt:new")
        #expect(content.state(setupError: nil, exited: false) == .terminal)
    }

    /// A restart or a close by another client, or by MCP: nothing in this window is
    /// awaited, the row is still in the state with the session that just went. The
    /// window cannot tell that from a restart that closed the session and could not
    /// open the next, after which nothing is coming. The window draws the row's
    /// terminal, and its pane, whose link to the session ended, holds the stopped
    /// screen with Restart back (`LocalSurfacePaneTests`): in transit it is never
    /// seen, and at rest it is there.
    @Test func aSessionThatWentWithNothingAwaitedIsTheHeldBackStoppedScreen() {
        #expect(drawn(Known(row: selected(session: "gt:old"), last: "gt:old", actingOn: nil,
                            exited: false)) == .terminal)
        // The row is in the state, so the pane's stopped screen has its Restart.
        #expect(LocalRowContent.resolve(selected: selectedRow, workspaces: state(of: selected(session: "gt:old")),
                                        last: "gt:old", actingOn: nil, agentOfSession: { _ in false })
            .rowKnown)
    }

    /// A child that exited by itself keeps its surface, and the stopped screen is
    /// drawn at once: the state says it ended.
    @Test func aChildThatExitedByItselfIsStoppedAtOnce() {
        #expect(drawn(Known(row: selected(session: "gt:1"), last: "gt:1", actingOn: nil,
                            exited: true)) == .stopped)
        // Also while its own restart is awaited.
        #expect(drawn(Known(row: selected(session: "gt:1"), last: "gt:1", actingOn: selectedRow,
                            exited: true)) == .stopped)
    }

    /// A row that was never started has no session, and nothing is on its way: the
    /// stopped screen at once, whose Restart starts it.
    @Test func aSelectedRowThatWasNeverStartedIsStoppedAtOnce() {
        #expect(drawn(Known(row: selected(session: ""), last: nil, actingOn: nil,
                            exited: false)) == .stopped)
        // Whatever session it had before.
        #expect(drawn(Known(row: selected(session: ""), last: "gt:before", actingOn: nil,
                            exited: false)) == .stopped)
    }

    /// The row is in no state of the local store: it was just closed, and the
    /// selection moves with the next reading. With the session it last had the pane
    /// stays on it, and its stopped screen, if its link ends, has no Restart (the
    /// window passes `rowKnown` as the pane's `canRestart`), since nothing can name
    /// the row, as for a row of another Mac that no state carries. With no session at
    /// all it is the held back stopped screen with no Restart. It does not draw
    /// nothing.
    @Test func aRowNoStateHasKeepsItsSurfaceOrIsStoppedWithNoRestart() {
        #expect(drawn(Known(row: nil, last: "gt:last", actingOn: nil, exited: false)) == .terminal)
        #expect(!LocalRowContent.resolve(selected: selectedRow, workspaces: state(of: nil), last: "gt:last",
                                         actingOn: nil, agentOfSession: { _ in false }).rowKnown)
        #expect(drawn(Known(row: nil, last: nil, actingOn: nil, exited: false)) == .ended(canRestart: false))
        #expect(RemoteStoppedContent(row: nil).canRestart == false)
    }

    /// Nothing selected is the placeholder, whatever the section is doing.
    @Test func nothingSelectedIsThePlaceholderWhateverElseIsTrue() {
        let content = LocalRowContent.resolve(selected: nil, workspaces: state(of: selected(session: "gt:1")),
                                              last: "gt:1", actingOn: selectedRow,
                                              agentOfSession: { _ in true })
        #expect(content == LocalRowContent(selected: false, session: nil, rowKnown: false,
                                           acting: false, isAgent: false))
        #expect(content.state(setupError: nil, exited: false) == .empty)
    }

    /// A setup error is what the pane says, with a row selected too.
    @Test func aSetupErrorWinsWithARowSelected() {
        let content = LocalRowContent.resolve(selected: selectedRow, workspaces: state(of: selected(session: "gt:1")),
                                              last: nil, actingOn: nil, agentOfSession: { _ in false })
        #expect(content.state(setupError: "no libghostty", exited: false)
            == .unavailable("no libghostty"))
    }

    /// The wording of the stopped screen: the row's kind when a state has the row,
    /// and otherwise what the core says of the session it last had.
    @Test func whetherTheRowIsAnAgent() {
        func agent(_ row: TerminalRow?, last: String?, coreSaysAgent: Bool) -> Bool {
            LocalRowContent.resolve(selected: selectedRow, workspaces: state(of: row), last: last,
                                    actingOn: nil, agentOfSession: { _ in coreSaysAgent }).isAgent
        }
        #expect(agent(selected(session: "gt:1", kind: RowKind.claude), last: nil, coreSaysAgent: false))
        #expect(!agent(selected(session: "gt:1"), last: nil, coreSaysAgent: true))
        #expect(agent(nil, last: "gt:last", coreSaysAgent: true))
        #expect(!agent(nil, last: "gt:last", coreSaysAgent: false))
        #expect(!agent(nil, last: nil, coreSaysAgent: true))
    }

    // MARK: The held back stopped screen

    /// A timer whose withdrawal does nothing, so a test can fire one that was
    /// withdrawn, which a real timer does when the two cross.
    @MainActor
    private final class DeafTimer {
        var fires: [@MainActor () -> Void] = []
        var timer: HoldTimer {
            HoldTimer { [self] _, fire in
                fires.append(fire)
                return {}
            }
        }
    }

    /// Nothing of the content exists before the time has passed, and it exists
    /// after.
    @Test func whatIsHeldBackIsShownOnlyWhenItsTimeHasPassed() {
        let timer = ManualHoldTimer()
        let model = HeldBackModel()
        #expect(!model.shows("gt:1"))
        model.wait(for: "gt:1", delay: LocalTerminalView.endedDelay, timer: timer.timer)
        #expect(timer.delays == [LocalTerminalView.endedDelay])
        #expect(!model.shows("gt:1"))
        timer.fire()
        #expect(model.shows("gt:1"))
        // Asked again for the same key, as a view is with every draw: no new wait.
        model.wait(for: "gt:1", delay: LocalTerminalView.endedDelay, timer: timer.timer)
        #expect(timer.delays.count == 1)
        #expect(model.shows("gt:1"))
    }

    /// Asking again while the wait runs does not start it over.
    @Test func askingAgainWhileWaitingStartsNoNewWait() {
        let timer = ManualHoldTimer()
        let model = HeldBackModel()
        model.wait(for: "gt:1", delay: .seconds(1), timer: timer.timer)
        model.wait(for: "gt:1", delay: .seconds(1), timer: timer.timer)
        #expect(timer.delays.count == 1)
        #expect(timer.cancelled == 0)
    }

    /// Another session starts a new wait: what was shown for the first is not shown
    /// for the second, and the first's wait is withdrawn.
    @Test func anotherSessionStartsANewWait() {
        let timer = ManualHoldTimer()
        let model = HeldBackModel()
        model.wait(for: "gt:1", delay: .seconds(1), timer: timer.timer)
        timer.fire()
        model.wait(for: "gt:2", delay: .seconds(1), timer: timer.timer)
        #expect(!model.shows("gt:1"))
        #expect(!model.shows("gt:2"))
        #expect(timer.delays.count == 2)
        timer.fire()
        #expect(model.shows("gt:2"))

        // And while the first still waits: it is withdrawn.
        let second = ManualHoldTimer()
        let other = HeldBackModel()
        other.wait(for: "gt:1", delay: .seconds(1), timer: second.timer)
        other.wait(for: "gt:2", delay: .seconds(1), timer: second.timer)
        #expect(second.cancelled == 1)
        #expect(second.waiting == 1)
    }

    /// A timer that fires although it was withdrawn shows nothing, for the session
    /// it was for and for the one that took its place.
    @Test func aStaleTimerShowsNothing() {
        let timer = DeafTimer()
        let model = HeldBackModel()
        model.wait(for: "gt:1", delay: .seconds(1), timer: timer.timer)
        model.wait(for: "gt:2", delay: .seconds(1), timer: timer.timer)
        timer.fires[0]()
        #expect(!model.shows("gt:1"))
        #expect(!model.shows("gt:2"))
        timer.fires[1]()
        #expect(model.shows("gt:2"))
    }

    /// The view went: its wait is withdrawn, nothing is shown, and a timer that
    /// fires all the same shows nothing.
    @Test func endingWithdrawsTheWaitAndShowsNothing() {
        let timer = DeafTimer()
        let model = HeldBackModel()
        model.wait(for: "gt:1", delay: .seconds(1), timer: timer.timer)
        model.end()
        timer.fires[0]()
        #expect(!model.shows("gt:1"))
        // Shown, then gone, then back: it waits again.
        model.wait(for: "gt:1", delay: .seconds(1), timer: timer.timer)
        timer.fires[1]()
        #expect(model.shows("gt:1"))
        model.end()
        #expect(!model.shows("gt:1"))
    }

    // MARK: Which session the pane shows

    private func row(session: String) -> TerminalRow {
        TerminalRow(id: UUID(), session: session, label: "Terminal 1", kind: RowKind.terminal,
                    running: true, exited: false, needsAttention: false)
    }

    /// The session the row has in the state as the pane is drawn, which after a
    /// restart is the new one, a main actor turn before the selection has read it.
    @Test func thePaneShowsTheSessionTheRowHasNow() {
        #expect(LocalRowContent.session(row: row(session: "gt:new"), last: "gt:old") == "gt:new")
        #expect(LocalRowContent.session(row: row(session: "gt:1"), last: nil) == "gt:1")
    }

    /// A row with no session has none, also when it had one before.
    @Test func aRowWithNoSessionShowsNone() {
        #expect(LocalRowContent.session(row: row(session: ""), last: "gt:old") == nil)
    }

    /// A row no state has is shown with the session it last had, as a row of another
    /// Mac is (`RemoteRowContent.resolve`).
    @Test func aRowNoStateHasIsShownWithItsLastSession() {
        #expect(LocalRowContent.session(row: nil, last: "gt:last") == "gt:last")
        #expect(LocalRowContent.session(row: nil, last: nil) == nil)
        #expect(LocalRowContent.session(row: nil, last: "") == nil)
    }

    @Test func aSetupErrorWinsOverAStoppedTerminal() {
        #expect(GhosttyPaneState.resolve(setupError: "no libghostty", session: "gt:1", exited: true)
            == .unavailable("no libghostty"))
    }

    @Test func nothingSelectedIsEmpty() {
        #expect(GhosttyPaneState.resolve(setupError: nil, session: nil) == .empty)
    }

    /// A selected session is not the same as nothing selected, whether or not a
    /// surface exists for it: it is never the placeholder. It is the terminal, whose
    /// pane makes the surface.
    @Test func aSelectionWithNoSurfaceIsNotEmpty() {
        #expect(GhosttyPaneState.resolve(setupError: nil, session: "gt:1") == .terminal)
    }

    /// The setup error wins over the selection. A stack that could not be built has
    /// no surfaces at all, so without this the user would be told "no terminal
    /// selected" about a substrate that cannot open one.
    @Test func aSetupErrorWinsOverEverything() {
        #expect(GhosttyPaneState.resolve(setupError: "no libghostty", session: "gt:1")
            == .unavailable("no libghostty"))
    }

    /// The Local header offers refreshing git status and adding a folder, and
    /// nothing else. There are no windows to arrange: every terminal is inside this
    /// app's own window.
    @Test func theLocalHeaderOffersRefreshAndAdd() {
        let buttons = ContentView.localSectionButtons(refresh: {}, add: {})
        #expect(buttons.map(\.system) == ["arrow.clockwise", "plus"])
    }

    @Test func attachingPinsTheSurfaceToItsContainer() {
        let surface = NSView()
        let container = SurfaceContainerView()
        SurfaceContainer.attach(surface, to: container)
        #expect(surface.superview === container)
        #expect(surface.translatesAutoresizingMaskIntoConstraints == false)
        #expect(container.constraints.count == 4)
    }

    /// Switching rows re-parents one view. This is the property the Task 1 spike
    /// established and everything since depends on: the surface is moved, never
    /// rebuilt, because rebuilding is what would lose the scrollback.
    @Test func attachingElsewhereMovesTheSurfaceRatherThanCopyingIt() {
        let surface = NSView()
        let first = SurfaceContainerView()
        let second = SurfaceContainerView()
        SurfaceContainer.attach(surface, to: first)
        SurfaceContainer.attach(surface, to: second)
        #expect(surface.superview === second)
        #expect(first.subviews.isEmpty)
        // Not eight. The constraints against the old container go with the view
        // when it leaves, and a pane switched between rows all day would otherwise
        // accumulate unsatisfiable ones.
        #expect(second.constraints.count == 4)
    }

    /// A container handed a different terminal must not end up holding two.
    @Test func attachingASecondSurfaceEvictsTheFirst() {
        let container = SurfaceContainerView()
        let first = NSView()
        let second = NSView()
        SurfaceContainer.attach(first, to: container)
        SurfaceContainer.attach(second, to: container)
        #expect(container.subviews.count == 1)
        #expect(container.subviews.first === second)
        #expect(first.superview == nil)
    }

    /// The one thing `dismantleNSView` must never do is take the surface with it.
    /// SwiftUI calls it whenever the pane leaves the view tree, and the terminal the
    /// user switched away from has to still be there when they switch back.
    ///
    /// Asserted as "the container lets go completely and the view is still usable",
    /// because that is what is falsifiable here: a `dismantleNSView` that freed the
    /// surface could not be written without the host losing it too, but one that left
    /// the container's constraints behind, or left the view unable to be attached
    /// again, is an easy mistake and would fail this.
    @Test func dismantlingDetachesTheSurfaceAndLeavesItUsable() {
        let surface = NSView()
        let container = SurfaceContainerView()
        SurfaceContainer.attach(surface, to: container)
        SurfaceContainer.dismantleNSView(container, coordinator: ())
        #expect(surface.superview == nil)
        #expect(container.subviews.isEmpty)
        // The constraints went with the view. One left behind here would be
        // unsatisfiable the moment the container is resized without it.
        #expect(container.constraints.isEmpty)
        let second = SurfaceContainerView()
        SurfaceContainer.attach(surface, to: second)
        #expect(surface.superview === second)
        #expect(second.constraints.count == 4)
    }

    /// The height the pane answers when it is offered a whole window.
    ///
    /// Hosted rather than inspected, because the answer is SwiftUI's and not
    /// something the view can be asked for directly. `NSHostingController` needs
    /// no window and no Metal device for the two placeholder states, and it is the
    /// same measurement the window makes of the pane when it decides how tall the
    /// row of sidebar, divider and pane has to be.
    private func heightOffered(_ pane: LocalTerminalView, window: NSSize) -> NSSize {
        NSHostingController(rootView: pane).sizeThatFits(in: window)
    }

    /// The pane must take the whole height it is offered even when it is showing a
    /// placeholder rather than a terminal.
    ///
    /// This is the fix for a real launch bug and the assertion fails without it.
    /// The window then used an `HSplitView`, which puts both halves in an
    /// `NSSplitView` whose height follows what its arranged subviews ask for, and the
    /// only thing that ever asked for the window was `SurfaceContainer`, whose
    /// `NSViewRepresentable` has no ideal size and so accepts whatever it is offered.
    /// With a placeholder in the pane the whole split view was this minimum, 240
    /// points, and an AppKit view laid out short of its superview keeps its bottom
    /// left origin, so the window's content sat in a 240 point strip at the bottom
    /// with everything above it empty. Measured in a 1369x1002 window:
    /// `NSSplitView own=(0,0 1369x240)` with no terminal open, `1369x1002` with one.
    /// The split is an `HStack` in a `GeometryReader` now, and the greed still has to
    /// be here: the pane is the half that has to fill.
    @Test func theEmptyPaneFillsTheHeightItIsOffered() {
        let stack = TerminalStack.testing()
        defer { stack.ghostty.shutDown() }
        #expect(stack.setupError == nil)
        let size = heightOffered(LocalTerminalView(setupError: stack.setupError,
                                                   panes: stack.panes,
                                                   session: nil),
                                 window: NSSize(width: 1369, height: 1002))
        #expect(size.height == 1002)
    }

    /// The same for the state a broken substrate shows. Separate because it is a
    /// different branch of the pane's `switch`, and a fix applied inside one branch
    /// rather than to the pane would pass the test above and fail this one.
    @Test func theUnavailablePaneFillsTheHeightItIsOffered() {
        let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil)
        #expect(stack.setupError != nil)
        let size = heightOffered(LocalTerminalView(setupError: stack.setupError,
                                                   panes: stack.panes,
                                                   session: nil),
                                 window: NSSize(width: 1369, height: 1002))
        #expect(size.height == 1002)
    }

    /// Filling the window must not cost the pane its minimum. That minimum is what
    /// the main window's own minimum size is built from, together with the sidebar's
    /// 240 points and the divider's 6, so the two constants are asserted to be the
    /// ones `SidebarWidth` hands out rather than two literals that agree today.
    ///
    /// `Double(...)` around the measured side is not noise: comparing a `CGFloat`
    /// with a `Double` inside `#expect` fails even for two values it prints as
    /// `480.0`, so the conversion is explicit.
    @Test func thePaneKeepsItsMinimumInAWindowSmallerThanIt() {
        let stack = TerminalStack.testing()
        defer { stack.ghostty.shutDown() }
        let size = heightOffered(LocalTerminalView(setupError: stack.setupError,
                                                   panes: stack.panes,
                                                   session: nil),
                                 window: NSSize(width: 100, height: 100))
        #expect(size.width == 480)
        #expect(size.height == 240)
        #expect(Double(size.width) == SidebarWidth.paneMinimum)
        #expect(Double(size.height) == SidebarWidth.paneMinimumHeight)
    }
}

/// The pane of a terminal of this Mac (`LocalSurfacePane`, through its model): its
/// surface while its link is made or live; once the session ended, the stopped screen
/// with Restart, held back for `LocalTerminalView.endedDelay` and never while this
/// window acts on the row; once the link was refused, the refusal with a Reconnect
/// that makes the pane again, which a helper that went away gets once by itself.
@MainActor
@Suite struct LocalSurfacePaneTests {
    /// A model on panes whose every link is a new `HandEndedLink`, shown, with its
    /// surface made.
    @MainActor
    private final class Rig {
        let host = PlainPaneHost()
        let bridges = PlainBridges()
        private(set) var links: [HandEndedLink] = []
        var link: HandEndedLink { links.last! }
        private(set) var panes: TerminalPanes!
        private(set) var model: LocalSurfacePaneModel!

        init() async {
            panes = TerminalPanes.plain(host: host, bridges: bridges) { [unowned self] _ in
                let link = HandEndedLink()
                links.append(link)
                return link
            }
            model = LocalSurfacePaneModel(panes: panes, session: "gt:1")
            model.appear()
            await controlUntil("the pane's surface") { self.model.pane?.surfaceId != nil }
        }
    }

    @Test func aShownPaneDrawsItsSurface() async {
        let rig = await Rig()
        let model = rig.model!
        #expect(model.pane?.ref == PaneSessionRef(source: .local, session: "gt:1"))
        #expect(model.drawn(canRestart: true) == .surface)
        #expect(model.surfaceView != nil)
        model.disappear()
        #expect(rig.panes.count == 0)
        await controlUntil("the surface destroyed") { rig.host.destroyed.count == 1 }
    }

    @Test func anEndedLinkDrawsTheStoppedScreenAfterTheDelayWithRestart() async {
        let rig = await Rig()
        let model = rig.model!
        let timer = ManualHoldTimer()
        rig.link.end(.sessionEnded)
        await controlUntil("the pane told the session ended") { model.pane?.state == .ended }
        model.update(timer: timer.timer)
        #expect(timer.delays == [LocalTerminalView.endedDelay])
        #expect(model.drawn(canRestart: true) == .nothing)
        timer.fire()
        #expect(model.drawn(canRestart: true) == .stopped(restart: true))
        // A row no state has: the same screen with no Restart.
        #expect(model.drawn(canRestart: false) == .stopped(restart: false))
        // Asked again, as the view is with every draw: no new wait.
        model.update(timer: timer.timer)
        #expect(timer.delays.count == 1)
        model.disappear()
        #expect(rig.panes.count == 0)
    }

    /// A restart from this window that takes longer than the hold: the old session's
    /// link ended, and while the restart is awaited the pane draws nothing rather than
    /// a stopped screen whose Restart the section would refuse.
    @Test func whileThisWindowActsOnTheRowTheStoppedScreenIsNotDrawn() async {
        let rig = await Rig()
        let model = rig.model!
        let timer = ManualHoldTimer()
        rig.link.end(.sessionEnded)
        await controlUntil("the pane told the session ended") { model.pane?.state == .ended }
        model.update(timer: timer.timer)
        timer.fire()
        #expect(model.drawn(canRestart: true, acting: true) == .nothing)
        #expect(model.drawn(canRestart: true, acting: false) == .stopped(restart: true))
        // A live pane draws its surface while acted on, as before.
        let other = await Rig()
        #expect(other.model.drawn(canRestart: true, acting: true) == .surface)
    }

    /// A link the server refused: its message, at once, with Reconnect, never "The
    /// process has exited", since the session has not ended. Reconnect makes the pane
    /// again from nothing: a new surface, bridge and link.
    @Test func aRefusedLinkDrawsItsMessageWithAReconnectThatMakesThePaneAgain() async {
        let rig = await Rig()
        let model = rig.model!
        let message = "this Wietty serves as many panes as it can"
        rig.link.end(.refused(code: "busy", message: message))
        await controlUntil("the pane refused") {
            if case .refused = model.pane?.state { true } else { false }
        }
        let timer = ManualHoldTimer()
        model.update(timer: timer.timer)
        #expect(timer.delays.isEmpty)
        #expect(model.drawn(canRestart: true) == .refused(message))
        #expect(rig.links.count == 1)
        // Not by itself: only a helper that went away is made again unasked.
        await Task { @MainActor in }.value
        #expect(rig.links.count == 1)

        model.reconnect()
        await controlUntil("a new surface") { model.pane?.surfaceId != nil }
        #expect(rig.links.count == 2)
        #expect(rig.bridges.all.count == 2)
        #expect(rig.host.created.count == 2)
        #expect(model.drawn(canRestart: true) == .surface)
        #expect(rig.panes.count == 1)
        #expect(rig.panes.opens(of: model.ref) == 1)
        model.disappear()
        #expect(rig.panes.count == 0)
    }

    /// The helper went away while the session runs: the pane is made again once, by
    /// itself, on the next turn, drawing nothing meanwhile. If the helper goes again,
    /// the refusal stays with its Reconnect.
    @Test func aHelperThatWentIsMadeAgainOnceByItself() async {
        let rig = await Rig()
        let model = rig.model!
        let timer = ManualHoldTimer()
        rig.bridges.all[0].helperWentAway()
        await controlUntil("the pane failed") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update(timer: timer.timer)
        #expect(model.drawn(canRestart: true) == .nothing)
        await controlUntil("the pane made again") { rig.bridges.all.count == 2 && model.pane?.surfaceId != nil }
        model.update(timer: timer.timer)
        #expect(model.drawn(canRestart: true) == .surface)
        #expect(rig.host.created.count == 2)

        rig.bridges.all[1].helperWentAway()
        await controlUntil("the pane failed again") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update(timer: timer.timer)
        #expect(model.drawn(canRestart: true) == .refused(TerminalPane.helperGoneText))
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
        let timer = ManualHoldTimer()
        let first = try #require(model.pane?.surfaceId)
        rig.panes.closeRequested(surface: first, processAlive: false)
        await controlUntil("the pane failed") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update(timer: timer.timer)
        #expect(model.drawn(canRestart: true) == .nothing)
        await controlUntil("the pane made again") { rig.host.created.count == 2 && model.pane?.surfaceId != nil }
        model.update(timer: timer.timer)
        #expect(model.drawn(canRestart: true) == .surface)

        let second = try #require(model.pane?.surfaceId)
        rig.panes.closeRequested(surface: second, processAlive: false)
        await controlUntil("the pane failed again") {
            if case .refused = model.pane?.state { true } else { false }
        }
        model.update(timer: timer.timer)
        #expect(model.drawn(canRestart: true) == .refused(TerminalPane.helperGoneText))
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
        #expect(rig.host.created.count == 2)
        model.disappear()
    }

    /// The view itself: appearing opens the session's pane, an ended link starts the
    /// held back wait through the view's own `onChange` (nothing calls `update` by
    /// hand here), and going closes the pane.
    @Test func theViewOpensItsPaneOnAppearAndClosesItWhenItGoes() async {
        var links: [HandEndedLink] = []
        let panes = TerminalPanes.plain { _ in
            let link = HandEndedLink()
            links.append(link)
            return link
        }
        let ref = PaneSessionRef(source: .local, session: "gt:1")
        let timer = ManualHoldTimer()
        let host = NSHostingView(rootView: AnyView(
            LocalSurfacePane(panes: panes, session: "gt:1", isAgent: false, canRestart: true,
                             onRestart: {}, endedTimer: timer.timer)))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        host.layoutSubtreeIfNeeded()
        await controlUntil("the pane opened") {
            host.layoutSubtreeIfNeeded()
            return panes.pane(for: ref)?.surfaceId != nil
        }
        #expect(timer.delays.isEmpty)
        links.last?.end(.sessionEnded)
        await controlUntil("the view started the held back wait") {
            host.layoutSubtreeIfNeeded()
            return timer.delays == [LocalTerminalView.endedDelay]
        }
        host.rootView = AnyView(Color.clear)
        await controlUntil("the pane closed") {
            host.layoutSubtreeIfNeeded()
            return panes.count == 0
        }
    }
}
