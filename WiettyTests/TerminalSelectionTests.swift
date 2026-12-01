import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// A `HoldTimer` the test fires itself: what was scheduled is kept, with its delay,
/// and runs only when the test says so. Nothing in these tests waits for time.
@MainActor
final class ManualHoldTimer {
    private(set) var delays: [Duration] = []
    private var pending: [Int: @MainActor () -> Void] = [:]
    private(set) var cancelled = 0

    var timer: HoldTimer {
        HoldTimer { [self] delay, fire in
            let index = delays.count
            delays.append(delay)
            pending[index] = fire
            return { [self] in
                if pending.removeValue(forKey: index) != nil { cancelled += 1 }
            }
        }
    }

    /// How many scheduled ends have neither fired nor been withdrawn.
    var waiting: Int { pending.count }

    /// The time of every pending hold has passed.
    func fire() {
        let due = pending
        pending = [:]
        due.sorted { $0.key < $1.key }.forEach { $0.value() }
    }
}

/// The selected row of this Mac and the session the pane shows for it
/// (`TerminalSelection`), fed states by hand: no store, no channel, no clock.
@MainActor
@Suite struct TerminalSelectionTests {
    /// What the selection told its two listeners, in order.
    private final class Heard {
        var sessions: [String?] = []
        var selected = 0
    }

    private let a = UUID()
    private let b = UUID()
    private let c = UUID()
    private let workspace = UUID()

    private func row(_ id: UUID, _ session: String, running: Bool = true) -> TerminalRow {
        TerminalRow(id: id, session: session, label: "Terminal", kind: RowKind.terminal,
                    running: running, exited: !running && !session.isEmpty, needsAttention: false)
    }

    private func state(_ rows: TerminalRow...) -> [Workspace] {
        [Workspace(id: workspace, name: "demo", terminals: rows)]
    }

    private func make(_ timer: ManualHoldTimer = ManualHoldTimer()) -> (TerminalSelection, Heard) {
        let selection = TerminalSelection(hold: .seconds(2), timer: timer.timer)
        let heard = Heard()
        selection.onChanged = { _, current in heard.sessions.append(current) }
        selection.onSelected = { heard.selected += 1 }
        return (selection, heard)
    }

    // MARK: The row and its session

    @Test func nothingIsSelectedAtFirst() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A")), connected: true)
        #expect(selection.row == nil)
        #expect(selection.current == nil)
        #expect(heard.sessions.isEmpty)
        #expect(heard.selected == 0)
    }

    /// Selecting a row shows the session it has, and says both: the session to the
    /// service, the selection to the router.
    @Test func selectingARowShowsTheSessionItHas() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        #expect(selection.select(row: b))
        #expect(selection.row == b)
        #expect(selection.current == "sess-B")
        #expect(heard.sessions == ["sess-B"])
        #expect(heard.selected == 1)
    }

    /// The row that is selected already is selected again: no session changes, and
    /// the selection is still said, which is what takes Settings off the row a user
    /// taps to leave it.
    @Test func selectingTheSelectedRowAgainIsStillSaid() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.select(row: a)
        selection.select(row: a)
        #expect(heard.sessions == ["sess-A"])
        #expect(heard.selected == 2)
    }

    /// A restart, by anyone: the row keeps its id and gets another session. The
    /// selection is the same row, the pane shows the new session, and nobody is told
    /// of a selection, so what covers the terminal stays.
    @Test func aRestartOfTheSelectedRowIsFollowedWithoutASelection() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        selection.select(row: a)
        selection.saw(state(row(a, "sess-A2"), row(b, "sess-B")), connected: true)
        #expect(selection.row == a)
        #expect(selection.current == "sess-A2")
        #expect(heard.sessions == ["sess-A", "sess-A2"])
        #expect(heard.selected == 1)
    }

    /// A restart of another row, and an open, change nothing of the selection.
    @Test func whatHappensToOtherRowsMovesNothing() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        selection.select(row: a)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B2"), row(c, "sess-C")), connected: true)
        #expect(selection.row == a)
        #expect(selection.current == "sess-A")
        #expect(heard.sessions == ["sess-A"])
        #expect(heard.selected == 1)
    }

    /// A row that stopped is still the row, and still has its session: the pane
    /// shows its stopped screen.
    @Test func aRowThatStoppedStaysSelectedWithItsSession() {
        let (selection, _) = make()
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.select(row: a)
        selection.saw(state(row(a, "sess-A", running: false)), connected: true)
        #expect(selection.row == a)
        #expect(selection.current == "sess-A")
    }

    /// Only a row the section's state has is selected. One it lacks was closed, or
    /// has not arrived, and the selection stays where it is.
    @Test func aRowTheStateLacksIsNotSelected() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.select(row: a)
        #expect(!selection.select(row: b))
        #expect(selection.row == a)
        #expect(selection.current == "sess-A")
        #expect(heard.selected == 1)
    }

    // MARK: The selected row leaves

    /// Closed, by anyone: the nearest running row below takes the pane, then the
    /// nearest above (`SelectionAfterRemoval`), and nobody is told of a selection.
    @Test func aRowThatLeftIsReplacedByItsNeighbour() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B"), row(c, "sess-C")), connected: true)
        selection.select(row: b)
        selection.saw(state(row(a, "sess-A"), row(c, "sess-C")), connected: true)
        #expect(selection.row == c)
        #expect(selection.current == "sess-C")
        selection.saw(state(row(a, "sess-A")), connected: true)
        #expect(selection.row == a)
        #expect(selection.current == "sess-A")
        #expect(heard.sessions == ["sess-B", "sess-C", "sess-A"])
        #expect(heard.selected == 1)
    }

    /// A neighbour that is not running is passed over, and with no running row left
    /// nothing is selected and the pane is empty.
    @Test func withNoRunningRowLeftNothingIsSelected() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A"), row(b, "", running: false)), connected: true)
        selection.select(row: a)
        selection.saw(state(row(b, "", running: false)), connected: true)
        #expect(selection.row == nil)
        #expect(selection.current == nil)
        #expect(heard.sessions == ["sess-A", nil])
        #expect(heard.selected == 1)
    }

    /// While the local store is not connected nothing is decided: it holds its last
    /// state, or none, and a row that is missing has not been closed. The pane keeps
    /// the session the row last had, and the first connected state decides.
    @Test func nothingIsDecidedWhileTheStoreIsNotConnected() {
        let (selection, _) = make()
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        selection.select(row: a)
        selection.saw([], connected: false)
        #expect(selection.row == a)
        #expect(selection.current == "sess-A")
        // Back, with the row: it was only the link.
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        #expect(selection.row == a)
        // Gone again, and back without it: now it was closed.
        selection.saw([], connected: false)
        selection.saw(state(row(b, "sess-B")), connected: true)
        #expect(selection.row == b)
        #expect(selection.current == "sess-B")
    }

    /// Emptying the pane (everything was torn down) selects nothing.
    @Test func aRequestForNoSessionEmptiesThePane() {
        let (selection, heard) = make()
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.select(row: a)
        selection.show(session: nil)
        #expect(selection.row == nil)
        #expect(selection.current == nil)
        #expect(heard.sessions == ["sess-A", nil])
    }

    // MARK: A request to show a session

    /// The core names a session (MCP's `select_process`). The row that has it is
    /// selected, and that is said: MCP may take the pane back from what covers it.
    @Test func aRequestForASessionSelectsTheRowThatHasIt() {
        let timer = ManualHoldTimer()
        let (selection, heard) = make(timer)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        selection.select(row: a)
        selection.show(session: "sess-B")
        #expect(selection.row == b)
        #expect(selection.current == "sess-B")
        #expect(heard.selected == 2)
        #expect(selection.heldSession == nil)
        #expect(timer.delays.isEmpty)
    }

    /// The session is no row's yet: the core asked while it opened the terminal, and
    /// the state that carries the row is on its way. The request is held, for two
    /// seconds, and nothing moves meanwhile.
    @Test func aRequestForASessionNoRowHasYetIsHeld() {
        let timer = ManualHoldTimer()
        let (selection, heard) = make(timer)
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.select(row: a)
        selection.show(session: "sess-new")
        #expect(selection.heldSession == "sess-new")
        #expect(timer.delays == [.seconds(2)])
        #expect(selection.row == a)
        #expect(selection.current == "sess-A")
        #expect(heard.selected == 1)
        // A state that still lacks it changes nothing.
        selection.saw(state(row(a, "sess-A")), connected: true)
        #expect(selection.heldSession == "sess-new")
        #expect(selection.row == a)
    }

    /// The first outcome: the row arrives before the time has passed, and is
    /// selected. The time limit is withdrawn, and firing it afterwards does nothing.
    @Test func aHeldRequestIsHonouredWhenItsRowArrives() {
        let timer = ManualHoldTimer()
        let (selection, heard) = make(timer)
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.select(row: a)
        selection.show(session: "sess-new")

        selection.saw(state(row(a, "sess-A"), row(b, "sess-new")), connected: true)
        #expect(selection.row == b)
        #expect(selection.current == "sess-new")
        #expect(heard.sessions == ["sess-A", "sess-new"])
        #expect(heard.selected == 2)
        #expect(selection.heldSession == nil)
        #expect(timer.waiting == 0)
        #expect(timer.cancelled == 1)
        timer.fire()
        #expect(selection.row == b)
    }

    /// The same for a restart MCP asked for: the row is there all along, and the
    /// request waits for the state in which it has the new session.
    @Test func aHeldRequestForARestartedRowIsHonouredByTheStateWithItsNewSession() {
        let timer = ManualHoldTimer()
        let (selection, heard) = make(timer)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        selection.select(row: a)
        selection.show(session: "sess-B2")
        #expect(selection.row == a)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B2")), connected: true)
        #expect(selection.row == b)
        #expect(selection.current == "sess-B2")
        #expect(heard.selected == 2)
    }

    /// The second outcome: the time passes first. The request is dropped, and the
    /// row that arrives after it is not selected.
    @Test func aHeldRequestIsDroppedWhenItsTimeHasPassed() {
        let timer = ManualHoldTimer()
        let (selection, heard) = make(timer)
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.select(row: a)
        selection.show(session: "sess-new")

        timer.fire()
        #expect(selection.heldSession == nil)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-new")), connected: true)
        #expect(selection.row == a)
        #expect(selection.current == "sess-A")
        #expect(heard.sessions == ["sess-A"])
        #expect(heard.selected == 1)
    }

    /// A selection the user makes while a request is held is the later of the two,
    /// and wins: the request is dropped, and its row arriving moves nothing.
    @Test func aSelectionMadeMeanwhileEndsAHeldRequest() {
        let timer = ManualHoldTimer()
        let (selection, _) = make(timer)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        selection.select(row: a)
        selection.show(session: "sess-new")
        selection.select(row: b)
        #expect(selection.heldSession == nil)
        #expect(timer.waiting == 0)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-B"), row(c, "sess-new")), connected: true)
        #expect(selection.row == b)
    }

    /// A later request takes the place of a held one, and the time of the first one
    /// does not end the second.
    @Test func aLaterRequestReplacesAHeldOne() {
        let timer = ManualHoldTimer()
        let (selection, _) = make(timer)
        selection.saw(state(row(a, "sess-A")), connected: true)
        selection.show(session: "sess-first")
        selection.show(session: "sess-second")
        #expect(selection.heldSession == "sess-second")
        #expect(timer.cancelled == 1)
        #expect(timer.waiting == 1)
        selection.saw(state(row(a, "sess-A"), row(b, "sess-first"), row(c, "sess-second")), connected: true)
        #expect(selection.row == c)
    }

    /// Two activations of one idle row, each asked to show (`ProjectStore.activateThrowing`):
    /// the second one's shell was asked to be shown as it opened, and is closed
    /// again because the row already has the first one's session. No row will ever
    /// have it. The store then asks for the row's own session, which takes the
    /// place of the held request, whether its row is there already or arrives after.
    @Test func aHeldRequestForAShellThatWasClosedAgainGivesWayToTheRowsOwnSession() {
        for rowIsThereAlready in [true, false] {
            let timer = ManualHoldTimer()
            let (selection, heard) = make(timer)
            let before = state(row(a, "sess-A"), row(b, ""))
            let after = state(row(a, "sess-A"), row(b, "sess-first"))
            selection.saw(before, connected: true)
            selection.select(row: a)

            selection.show(session: "sess-second-shell")
            #expect(selection.heldSession == "sess-second-shell")
            if rowIsThereAlready { selection.saw(after, connected: true) }
            #expect(selection.row == a)
            selection.show(session: "sess-first")
            if !rowIsThereAlready {
                #expect(selection.heldSession == "sess-first")
                selection.saw(after, connected: true)
            }
            #expect(selection.row == b)
            #expect(selection.current == "sess-first")
            #expect(selection.heldSession == nil)
            #expect(heard.selected == 2)
            // Nothing of the shell that went is left to fire.
            #expect(timer.waiting == 0)
            timer.fire()
            #expect(selection.row == b)
        }
    }

    /// A request for nothing ends a held one too.
    @Test func emptyingThePaneEndsAHeldRequest() {
        let timer = ManualHoldTimer()
        let (selection, _) = make(timer)
        selection.show(session: "sess-new")
        selection.show(session: nil)
        #expect(selection.heldSession == nil)
        selection.saw(state(row(a, "sess-new")), connected: true)
        #expect(selection.row == nil)
    }

    // MARK: Reading the state

    /// What `follow` is handed is read at once, and again before a selection is
    /// made, so a selection never decides on a state older than the store's: an
    /// answer arrives after the state its action produced.
    @Test func aSelectionReadsTheStateAsItIsNow() {
        final class Source { var rows = TerminalSelection.Rows() }
        let source = Source()
        let (selection, _) = make()
        selection.follow { source.rows }
        #expect(!selection.select(row: a))
        // The store got a state; no main actor turn has passed for an observer.
        source.rows = .init(workspaces: state(row(a, "sess-A")), connected: true)
        #expect(selection.select(row: a))
        #expect(selection.current == "sess-A")
        // And the same for a request that names a session.
        source.rows = .init(workspaces: state(row(a, "sess-A"), row(b, "sess-B")), connected: true)
        selection.show(session: "sess-B")
        #expect(selection.row == b)
        #expect(selection.heldSession == nil)
    }

    /// The app's own timer ends a hold by a sleep that the returned closure cancels.
    /// A cancelled one never fires; that it is the two seconds is the constant.
    @Test func theAppHoldsARequestForTwoSeconds() {
        #expect(TerminalSelection.showHold == .seconds(2))
    }
}
