import Foundation
import WiettyCore
import WiettyShared

// What the views draw of a process, test or check, from the row the channel's `jobs`
// part carries. Pure, so every rule is asserted without a view.

extension JobRow {
    /// Whether the row counts as running for its buttons: up, on its way up or down,
    /// or orphaned (still alive, its definition gone from `wietty.json`).
    var isRunning: Bool {
        switch state {
        case .running, .starting, .stopping, .orphaned: return true
        case .idle, .finished, .failed: return false
        }
    }

    /// The status dot, as `processDot(for:)` gives it for the same state.
    var dot: ProcessDot {
        switch state {
        case .running, .orphaned, .stopping: return ProcessDot(fill: .filled, color: .green)
        case .finished: return ProcessDot(fill: .open, color: .green)
        case .failed: return ProcessDot(fill: .open, color: .red)
        case .idle, .starting: return ProcessDot(fill: .open, color: .gray)
        }
    }

    /// "Failed (exit N)" for a failed row, and nil for any other.
    var failureText: String? {
        guard state == .failed else { return nil }
        return exitCode.map { "Failed (exit \($0))" } ?? "Failed"
    }

    var isOrphaned: Bool { state == .orphaned }

    /// Whether the row is at rest and can be started: idle, finished or failed.
    var canStart: Bool { !isRunning }

    /// Calls `start` only for a row at rest (`canStart`). What a view does for Start
    /// in a process's menu, a click on a test's button and Run on a check: on a row
    /// that runs, nothing, as the old views did, rather than a request the serving
    /// Mac refuses with "It is already running."
    func whenStartable(_ start: () -> Void) {
        if canStart { start() }
    }

    /// The row as it is drawn: everything but `logEnd`, which moves with every line
    /// the job writes and draws nothing.
    var drawn: JobRow {
        var row = self
        row.logEnd = 0
        return row
    }
}

extension JobWorkspace {
    /// The checks that ask for action, in the order the part lists them. What the
    /// card's `!` marker is drawn for, and what its popover lists.
    var checksNeedingAction: [JobRow] { checks.filter { $0.actionNeeded == true } }
}

extension JobWorkspace {
    /// What of the entry a card draws: everything but each row's `logEnd`, which moves
    /// with every line a job writes and draws nothing. What the card compares
    /// (`WorkspaceCardView.Compared`), so a busy process does not draw its card again
    /// for every line, and a row that changes state does.
    var drawn: JobWorkspace {
        JobWorkspace(workspace: workspace, processes: processes.map(\.drawn), tests: tests.map(\.drawn),
                     checks: checks.map(\.drawn))
    }

    /// What a card compares when its process rows and test buttons read their own
    /// live rows (`WorkspaceCardView.liveJob`): of the processes and tests only which
    /// there are, in order, by name and kind, so a change of state redraws only that
    /// row's leaf; of the checks all that is drawn, since the card's own body draws
    /// them (the `!` marker and the Checks submenu).
    var shape: JobWorkspace {
        func named(_ rows: [JobRow]) -> [JobRow] {
            rows.map { JobRow(name: $0.name, state: .idle, kind: $0.kind) }
        }
        return JobWorkspace(workspace: workspace, processes: named(processes), tests: named(tests),
                            checks: checks.map(\.drawn))
    }
}

/// One entry of a process row's context menu.
enum ProcessRowMenuItem: Equatable {
    case start, stop, restart, kill, separator, openLog, clearLog, copyId
}

/// One of the buttons a process row shows while hovered.
enum ProcessRowButton: Equatable {
    case start, stop, restart, openLog
}

/// One entry of a test button's context menu.
enum TestMenuItem: Equatable {
    case run, cancel, separator, openLog, clearLog, copyId
}

/// What a process row and a test button offer, from their row. Values, so the rules
/// are asserted without a view.
enum JobRowMenus {
    /// The process row's menu. An orphaned row offers neither Start nor Restart: its
    /// definition left `wietty.json`, and the serving Mac answers `invalid` to both.
    ///
    /// - Parameter copiesId: whether the section offers Copy ID for agent, which only
    ///   this Mac's does (a `ManagedProcessID` means something only to its MCP).
    static func process(_ row: JobRow, copiesId: Bool) -> [ProcessRowMenuItem] {
        var items: [ProcessRowMenuItem] = row.isOrphaned ? [.stop, .kill] : [.start, .stop, .restart, .kill]
        items += [.separator, .openLog, .clearLog]
        if copiesId { items.append(.copyId) }
        return items
    }

    /// The hover buttons: Stop and Restart while running (Stop alone for an orphan),
    /// Start otherwise, and Open log always.
    static func processButtons(_ row: JobRow) -> [ProcessRowButton] {
        let run: [ProcessRowButton]
        if row.canStart {
            run = [.start]
        } else {
            run = row.isOrphaned ? [.stop] : [.stop, .restart]
        }
        return run + [.openLog]
    }

    /// A test button's menu: Run, Cancel while it runs, then its log.
    static func test(_ row: JobRow, copiesId: Bool) -> [TestMenuItem] {
        var items: [TestMenuItem] = [.run]
        if row.isRunning { items.append(.cancel) }
        items += [.separator, .openLog, .clearLog]
        if copiesId { items.append(.copyId) }
        return items
    }
}
