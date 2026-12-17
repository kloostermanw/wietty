import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// The status bar's count, made from this Mac's channel state: terminals and agents
/// from the rows' `running`, processes and tests from the `jobs` part.
@Suite struct RunningCountsTests {
    private func row(_ kind: String, running: Bool) -> TerminalRow {
        TerminalRow(id: UUID(), session: "s", label: "x", kind: kind, running: running,
                    exited: !running, needsAttention: false)
    }

    private func workspace(_ rows: [TerminalRow]) -> Workspace {
        Workspace(id: UUID(), name: "w", terminals: rows)
    }

    private func job(_ name: String, _ state: JobState) -> JobRow {
        JobRow(name: name, state: state, logEnd: 0)
    }

    @Test func anEmptyStoreCountsZero() {
        #expect(RunningProcessCounts.make(workspaces: [], jobs: [])
            == RunningProcessCounts(terminals: 0, agents: 0, processes: 0, tests: 0))
    }

    @Test func aMixOfRowsAndJobsIsCountedAcrossWorkspacesByKind() {
        let a = workspace([row(RowKind.terminal, running: true), row(RowKind.claude, running: true),
                           row(RowKind.claude, running: false)])
        let b = workspace([row(RowKind.terminal, running: true), row(RowKind.terminal, running: false)])
        let jobs = [
            JobWorkspace(workspace: a.id,
                         processes: [job("web", .running), job("q", .idle), job("old", .orphaned)],
                         tests: [job("unit", .starting), job("ui", .failed)],
                         checks: [job("c", .running)]),
            JobWorkspace(workspace: b.id,
                         processes: [job("w", .stopping), job("x", .finished)],
                         tests: [job("t", .running)], checks: []),
        ]
        #expect(RunningProcessCounts.make(workspaces: [a, b], jobs: jobs)
            == RunningProcessCounts(terminals: 2, agents: 1, processes: 3, tests: 2))
    }

    @Test func aStoppedRowAndAnExitedJobCountNothing() {
        let a = workspace([row(RowKind.claude, running: false)])
        let jobs = [JobWorkspace(workspace: a.id, processes: [job("p", .finished)],
                                 tests: [job("t", .failed)], checks: [])]
        #expect(RunningProcessCounts.make(workspaces: [a], jobs: jobs).total == 0)
    }

    @Test func aStoreWithoutAJobsPartStillCountsItsTerminals() {
        let a = workspace([row(RowKind.terminal, running: true), row(RowKind.claude, running: true)])
        #expect(RunningProcessCounts.make(workspaces: [a], jobs: [])
            == RunningProcessCounts(terminals: 1, agents: 1, processes: 0, tests: 0))
    }
}
