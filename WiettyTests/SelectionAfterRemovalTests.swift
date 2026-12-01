import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// Which row takes the pane when the selected one has left its section.
@Suite struct SelectionAfterRemovalTests {
    /// A row for the tests, running with a session unless told otherwise.
    private func row(_ id: UUID = UUID(), running: Bool = true, session: String? = nil) -> TerminalRow {
        TerminalRow(id: id, session: session ?? "sess-\(id.uuidString.prefix(4))", label: "zsh",
                    kind: RowKind.terminal, running: running, exited: !running, needsAttention: false)
    }

    private func workspace(_ rows: [TerminalRow]) -> Workspace {
        Workspace(id: UUID(), name: "site", terminals: rows)
    }

    /// The same workspaces without one row.
    private func without(_ removed: UUID, _ workspaces: [Workspace]) -> [Workspace] {
        workspaces.map { workspace in
            var workspace = workspace
            workspace.terminals.removeAll { $0.id == removed }
            return workspace
        }
    }

    @Test func theRowBelowIsChosenFirst() {
        let above = row(), removed = row(), below = row(), further = row()
        let before = [workspace([above, removed, below, further])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: without(removed.id, before)) == below.id)
    }

    /// The nearest below, not the first in the workspace.
    @Test func theNearestRowBelowIsChosen() {
        let top = row(), removed = row(), stopped = row(running: false), below = row()
        let before = [workspace([top, removed, stopped, below])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: without(removed.id, before)) == below.id)
    }

    /// The removed row was the last of its workspace: nothing is below it, so the
    /// nearest above.
    @Test func theRowAboveIsChosenWhenTheRemovedRowWasTheLast() {
        let top = row(), above = row(), removed = row()
        let before = [workspace([top, above, removed])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: without(removed.id, before)) == above.id)
    }

    /// Rows below exist but none runs: the nearest above that does.
    @Test func theRowAboveIsChosenWhenNoRowBelowIsRunning() {
        let top = row(), stoppedAbove = row(running: false), removed = row()
        let below = row(running: false), noSession = row(running: true, session: "")
        let before = [workspace([top, stoppedAbove, removed, below, noSession])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: without(removed.id, before)) == top.id)
    }

    /// Nothing else runs in the row's own workspace: the first running row of the
    /// section, in the section's order, whichever side of the workspace it is on.
    @Test func anotherWorkspacesFirstRunningRowIsChosenWhenItsOwnHasNone() {
        let removed = row(), stopped = row(running: false)
        let earlierStopped = row(running: false), earlier = row(), later = row()
        let before = [workspace([earlierStopped, earlier]), workspace([stopped, removed]),
                      workspace([later])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: without(removed.id, before)) == earlier.id)
        // With only a later workspace to offer one.
        let only = [workspace([stopped, removed]), workspace([later])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: only,
                                           after: without(removed.id, only)) == later.id)
    }

    /// A row of the same workspace is chosen before a row of an earlier one.
    @Test func itsOwnWorkspaceComesBeforeAnyOther() {
        let earlier = row(), above = row(), removed = row()
        let before = [workspace([earlier]), workspace([above, removed])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: without(removed.id, before)) == above.id)
    }

    @Test func anEmptySectionChoosesNothing() {
        let removed = row()
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: [workspace([removed])],
                                           after: [workspace([])]) == nil)
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: [workspace([removed])],
                                           after: []) == nil)
    }

    /// Rows are left, in its workspace and in others, and none has a running
    /// session: a stopped one, one with no session. Nothing is chosen.
    @Test func rowsThatAreNotRunningAreNotChosen() {
        let removed = row()
        let stopped = row(running: false), noSession = row(running: false, session: "")
        let elsewhere = row(running: false)
        let before = [workspace([stopped, removed, noSession]), workspace([elsewhere])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: without(removed.id, before)) == nil)
    }

    /// Whether a neighbour runs is asked of the rows as they are now, not as they
    /// were: one that ran before and has stopped since is passed over, and one that
    /// was stopped and runs now is chosen.
    @Test func whetherARowRunsIsReadFromTheStateAfter() {
        let removed = row(), below = row(), further = row(running: false)
        let before = [workspace([removed, below, further])]
        var after = without(removed.id, before)
        after[0].terminals[0].running = false
        after[0].terminals[1].running = true
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before, after: after) == further.id)
    }

    /// A neighbour that left in the same state is not chosen.
    @Test func aNeighbourThatLeftTooIsNotChosen() {
        let above = row(), removed = row(), below = row()
        let before = [workspace([above, removed, below])]
        let after = without(below.id, without(removed.id, before))
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before, after: after) == above.id)
    }

    /// The whole workspace went with the row: the first running row of the section.
    @Test func aRowWhoseWorkspaceLeftFallsBackToTheSection() {
        let removed = row(), sibling = row(), other = row()
        let before = [workspace([removed, sibling]), workspace([other])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: before,
                                           after: [before[1]]) == other.id)
    }

    /// A `before` that never had the row says nothing of its neighbours: the first
    /// running row of the section.
    @Test func aRowTheStateBeforeNeverHadFallsBackToTheSection() {
        let first = row(running: false), second = row()
        let after = [workspace([first, second])]
        #expect(SelectionAfterRemoval.next(removed: UUID(), before: [], after: after) == second.id)
        #expect(SelectionAfterRemoval.next(removed: UUID(), before: after, after: after) == second.id)
    }

    /// The removed row is never its own replacement, should a caller ask while the
    /// row is still there.
    @Test func theRemovedRowIsNeverChosen() {
        let removed = row()
        let state = [workspace([removed])]
        #expect(SelectionAfterRemoval.next(removed: removed.id, before: state, after: state) == nil)
    }
}

/// What a state of its section means for the selected row: kept, replaced or
/// dropped, and what is remembered of it meanwhile.
@Suite struct SelectedRowTrackTests {
    private let selected = UUID()
    private let neighbour = UUID()

    private func row(_ id: UUID, session: String, running: Bool = true) -> TerminalRow {
        TerminalRow(id: id, session: session, label: "zsh", kind: RowKind.terminal,
                    running: running, exited: !running, needsAttention: false)
    }

    /// One workspace with the selected row, when it has a session to carry, and its
    /// neighbour.
    private func state(selected session: String?, neighbourRuns: Bool = true) -> [Workspace] {
        var rows: [TerminalRow] = []
        if let session { rows.append(row(selected, session: session)) }
        rows.append(row(neighbour, session: "sess-n", running: neighbourRuns))
        return [Workspace(id: UUID(), name: "site", terminals: rows)]
    }

    @Test func aRowThatIsThereIsKeptAndItsSessionRemembered() {
        var track = SelectedRowTrack()
        #expect(track.saw(state(selected: "old"), connected: true, row: selected) == .keep)
        #expect(track.session == "old")
        #expect(track.saw(state(selected: "new"), connected: true, row: selected) == .keep)
        #expect(track.session == "new")
    }

    /// A row that is still there but has no session stays selected, and no session
    /// of before is remembered for it.
    @Test func aRowWithNoSessionIsKeptAndRemembersNone() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw(state(selected: ""), connected: true, row: selected) == .keep)
        #expect(track.session == nil)
    }

    @Test func aRowThatLeftIsReplacedByItsNeighbour() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .select(neighbour))
    }

    @Test func aRowThatLeftWithNoRunningRowLeftIsDropped() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw(state(selected: nil, neighbourRuns: false), connected: true, row: selected) == .clear)
        var alone = SelectedRowTrack()
        _ = alone.saw(state(selected: "old"), connected: true, row: selected)
        #expect(alone.saw([], connected: true, row: selected) == .clear)
    }

    /// The connection dropped. The store keeps its last state, so the row is still
    /// found, the selection stays and so does the session to show.
    @Test func theSelectionIsKeptWhileTheConnectionIsDown() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw(state(selected: "old"), connected: false, row: selected) == .keep)
        #expect(track.session == "old")
    }

    /// The connection was edited: a new store under the same id, which holds nothing
    /// until its first state. The row is missing from a store that is not connected,
    /// which is not a row that was closed. The selection stays, with the session the
    /// row last had, and nothing is decided.
    @Test func theSelectionIsKeptWhileAReplacedStoreHoldsNothingYet() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw([], connected: false, row: selected) == .keep)
        #expect(track.session == "old")
        #expect(track.saw([], connected: false, row: selected) == .keep)
    }

    /// The connection is back and the row is in its first state: the selection is
    /// as it was, on the session the row has now.
    @Test func theSelectionIsKeptWhenTheConnectionReturnsWithTheRow() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        _ = track.saw([], connected: false, row: selected)
        #expect(track.saw(state(selected: "old"), connected: true, row: selected) == .keep)
        #expect(track.session == "old")
        // Or restarted while this Mac was away.
        #expect(track.saw(state(selected: "new"), connected: true, row: selected) == .keep)
        #expect(track.session == "new")
    }

    /// The connection is back and the row was closed while it was down. That is
    /// decided by the first state after the return, from where the row stood in the
    /// last state that had it.
    @Test func aRowClosedWhileTheConnectionWasDownIsReplacedWhenItReturns() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw(state(selected: "old"), connected: false, row: selected) == .keep)
        #expect(track.saw([], connected: false, row: selected) == .keep)
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .select(neighbour))
    }

    /// A row that left is said to have left once. The states that follow still lack
    /// it, and say nothing, whether or not the selection has moved meanwhile.
    @Test func aRowThatLeftIsReportedOnce() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .select(neighbour))
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .keep)
        #expect(track.saw(state(selected: nil, neighbourRuns: false), connected: true, row: selected) == .keep)
        #expect(track.saw([], connected: true, row: selected) == .keep)

        var dropped = SelectedRowTrack()
        _ = dropped.saw(state(selected: "old"), connected: true, row: selected)
        #expect(dropped.saw([], connected: true, row: selected) == .clear)
        #expect(dropped.saw([], connected: true, row: selected) == .keep)
        #expect(dropped.saw(state(selected: nil), connected: true, row: selected) == .keep)
    }

    /// A row that is back in a state is a row again: when it leaves a second time,
    /// that is said too.
    @Test func aRowThatCameBackAndLeftAgainIsReportedAgain() {
        var track = SelectedRowTrack()
        _ = track.saw(state(selected: "old"), connected: true, row: selected)
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .select(neighbour))
        #expect(track.saw(state(selected: "back"), connected: true, row: selected) == .keep)
        #expect(track.session == "back")
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .select(neighbour))
    }

    /// A row no state has carried yet (the answer to an open, ahead of anything this
    /// has been shown) has not left: nothing is decided until it has been seen.
    @Test func aRowThatWasNeverSeenIsNotARowThatLeft() {
        var track = SelectedRowTrack()
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .keep)
        #expect(track.saw([], connected: true, row: selected) == .keep)
        #expect(track.session == nil)
        #expect(track.saw(state(selected: "new"), connected: true, row: selected) == .keep)
        #expect(track.saw(state(selected: nil), connected: true, row: selected) == .select(neighbour))
    }
}

/// Questions about a row of a section's state.
@Suite struct SelectedRowTests {
    private func row(session: String, running: Bool) -> TerminalRow {
        TerminalRow(id: UUID(), session: session, label: "zsh", kind: RowKind.terminal,
                    running: running, exited: false, needsAttention: false)
    }

    @Test func aRunningSessionIsARunningRowWithASession() {
        #expect(SelectedRow.hasRunningSession(row(session: "s", running: true)))
        #expect(!SelectedRow.hasRunningSession(row(session: "s", running: false)))
        #expect(!SelectedRow.hasRunningSession(row(session: "", running: true)))
        #expect(!SelectedRow.hasRunningSession(row(session: "", running: false)))
    }

    @Test func aRowIsFoundByItsIdWithItsWorkspace() {
        let first = row(session: "a", running: true), second = row(session: "b", running: true)
        let workspaces = [Workspace(id: UUID(), name: "api", terminals: [first]),
                          Workspace(id: UUID(), name: "web", terminals: [second])]
        let found = SelectedRow.find(second.id, in: workspaces)
        #expect(found?.row == second)
        #expect(found?.workspace.name == "web")
        #expect(SelectedRow.find(UUID(), in: workspaces) == nil)
        #expect(SelectedRow.find(first.id, in: []) == nil)
    }
}
