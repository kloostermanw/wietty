import Foundation
import WiettyShared

/// What to select when the selected row has left its section.
///
/// A row leaves when it is closed, by this Mac, by the Mac that serves it or by any
/// other client. The pane then has nothing of that row to show, and the choice of
/// what to show instead is made here, by the client whose pane it is, from the rows
/// as they were and as they are.
enum SelectionAfterRemoval {
    /// The row to select when `removed` is gone: the nearest row below it in its
    /// workspace that has a running session, then the nearest above, then the first
    /// such row of the section, then nil.
    ///
    /// - Parameter removed: the id of the row that left.
    /// - Parameter before: the section's workspaces from a state that still had the
    ///   row. That is what says where it stood: its workspace and its neighbours.
    /// - Parameter after: the section's workspaces now. A neighbour is only chosen
    ///   when it is in here, with a running session (`SelectedRow.hasRunningSession`).
    ///
    /// A `before` that never had the row has no neighbours to offer, so the answer is
    /// then the first row of the section with a running session.
    static func next(removed: UUID, before: [Workspace], after: [Workspace]) -> UUID? {
        var running: Set<UUID> = []
        var firstRunning: UUID?
        for row in after.flatMap(\.terminals)
        where row.id != removed && SelectedRow.hasRunningSession(row) {
            running.insert(row.id)
            if firstRunning == nil { firstRunning = row.id }
        }
        for workspace in before {
            guard let index = workspace.terminals.firstIndex(where: { $0.id == removed }) else { continue }
            let below = workspace.terminals[(index + 1)...]
            if let next = below.first(where: { running.contains($0.id) }) { return next.id }
            let above = workspace.terminals[..<index].reversed()
            if let next = above.first(where: { running.contains($0.id) }) { return next.id }
            break
        }
        return firstRunning
    }
}

/// What a tap on a row does first.
enum RowTap: Equatable {
    /// The row is put in the pane at once and `activate` is sent after it. Its
    /// answer is not needed to show the row, and a failure is still reported.
    case showThenActivate
    /// `activate` is awaited, and the row is put in the pane when it has answered:
    /// the row has nothing to show until then.
    case activateThenShow

    /// A row with a running session is shown at once. Any other row (no session, an
    /// ended one, an agent that fell back to its shell) is activated first.
    static func rule(for row: TerminalRow) -> RowTap {
        SelectedRow.hasRunningSession(row) ? .showThenActivate : .activateThenShow
    }
}

/// Questions about a row of a section's state.
enum SelectedRow {
    /// Whether a row has a session that is running: `running` is true and `session`
    /// is not empty. This is the one meaning of "a running session" for the tap rule
    /// and for the choice after a removal.
    static func hasRunningSession(_ row: TerminalRow) -> Bool {
        row.running && !row.session.isEmpty
    }

    /// The row with an id, and the workspace it is in, or nil when no workspace of
    /// the state has it.
    static func find(_ terminal: UUID, in workspaces: [Workspace]) -> (row: TerminalRow, workspace: Workspace)? {
        for workspace in workspaces {
            if let row = workspace.terminals.first(where: { $0.id == terminal }) {
                return (row, workspace)
            }
        }
        return nil
    }
}

/// What the pane remembers of the selected row between two states of its section, and
/// what a state means for the selection.
///
/// A value with one mutating step, so the rule is asserted without a view. Whoever
/// holds the selection feeds it every state of the row's section: the view that
/// shows a row (`TerminalPaneView`), which hands on what it decides for a row of
/// another Mac, and `TerminalSelection` for a row of this Mac.
///
/// **While the section is not connected nothing is decided.** A store keeps its last
/// state through a drop, and a store that replaces an edited connection's starts
/// empty, so a row that is missing from a store that is not connected has not been
/// closed: the selection stays, and the pane keeps showing the session the row last
/// had. The decision is made by the first state after the connection is back.
///
/// **A row that was never seen is not a row that left.** Nothing is decided for a row
/// no state has carried yet.
struct SelectedRowTrack: Equatable {
    /// The workspaces of the last state that had the row. Empty until one did.
    private(set) var before: [Workspace] = []
    /// The session the row had in that state, or nil when it had none. What the pane
    /// shows while the row cannot be looked up.
    private(set) var session: String?
    /// The row has left and that has been said. It is said once: a later state that
    /// still lacks the row says nothing, whether or not the selection has moved by
    /// then. A state that has the row again starts over.
    private(set) var reported = false

    enum Step: Equatable {
        /// The selection stays as it is.
        case keep
        /// The row left: select this one in its place. Answered once per leaving.
        case select(UUID)
        /// The row left and no row takes its place. Answered once per leaving.
        case clear
    }

    /// Takes in one state of the row's section.
    ///
    /// - Parameter connected: the section's store is `.connected`, so `workspaces` is
    ///   current.
    mutating func saw(_ workspaces: [Workspace], connected: Bool, row: UUID) -> Step {
        if let found = SelectedRow.find(row, in: workspaces) {
            before = workspaces
            session = found.row.session.isEmpty ? nil : found.row.session
            reported = false
            return .keep
        }
        guard connected, !before.isEmpty, !reported else { return .keep }
        reported = true
        if let next = SelectionAfterRemoval.next(removed: row, before: before, after: workspaces) {
            return .select(next)
        }
        return .clear
    }
}
