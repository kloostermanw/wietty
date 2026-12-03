import Testing
import AppKit
import SwiftUI
import WiettyShared
@testable import Wietty

/// The pane's container and the wait that holds a stopped screen back, which need
/// neither a Metal device nor a window: the view hierarchy surgery that showing a
/// surface performs, the size the pane takes in a window, and `HeldBackModel`. That
/// surgery is the load bearing property of the whole substrate, and it is testable
/// with plain `NSView`s because `SurfaceContainer` deliberately knows nothing about
/// libghostty.
@MainActor
@Suite struct SurfaceContainerTests {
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
        model.wait(for: "gt:1", delay: TerminalPaneView.endedDelay, timer: timer.timer)
        #expect(timer.delays == [TerminalPaneView.endedDelay])
        #expect(!model.shows("gt:1"))
        timer.fire()
        #expect(model.shows("gt:1"))
        // Asked again for the same key, as a view is with every draw: no new wait.
        model.wait(for: "gt:1", delay: TerminalPaneView.endedDelay, timer: timer.timer)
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
    private func heightOffered(_ pane: TerminalPaneView, window: NSSize) -> NSSize {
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
        let size = heightOffered(TerminalPaneView(panes: stack.panes,
                                                  setupError: stack.setupError,
                                                  row: nil),
                                 window: NSSize(width: 1369, height: 1002))
        #expect(size.height == 1002)
    }

    /// The same for the state a broken substrate shows. Separate because it is a
    /// different branch of the pane's `switch`, and a fix applied inside one branch
    /// rather than to the pane would pass the test above and fail this one.
    @Test func theUnavailablePaneFillsTheHeightItIsOffered() {
        let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil)
        #expect(stack.setupError != nil)
        let size = heightOffered(TerminalPaneView(panes: stack.panes,
                                                  setupError: stack.setupError,
                                                  row: nil),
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
        let size = heightOffered(TerminalPaneView(panes: stack.panes,
                                                  setupError: stack.setupError,
                                                  row: nil),
                                 window: NSSize(width: 100, height: 100))
        #expect(size.width == 480)
        #expect(size.height == 240)
        #expect(Double(size.width) == SidebarWidth.paneMinimum)
        #expect(Double(size.height) == SidebarWidth.paneMinimumHeight)
    }
}
