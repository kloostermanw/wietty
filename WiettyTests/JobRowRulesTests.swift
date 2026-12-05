import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What the card's views draw of a row of the channel's `jobs` part, and what they
/// offer for it. The rules the views had for a `ManagedProcess`, now of a `JobRow`.
@MainActor
@Suite struct JobRowRulesTests {
    private func row(_ state: JobState, exitCode: Int? = nil) -> JobRow {
        JobRow(name: "npm", state: state, exitCode: exitCode, kind: "long_running", logEnd: 12)
    }

    /// The core's state for the same row, which the old views drew from.
    private func processState(_ state: JobState) -> ProcessState {
        switch state {
        case .idle: return .idle
        case .starting: return .starting
        case .running: return .running
        case .stopping: return .stopping
        case .finished: return .finished
        case .failed: return .failed(3)
        case .orphaned: return .orphaned
        }
    }

    nonisolated private static let states: [JobState] = [.idle, .starting, .running, .stopping, .finished, .failed, .orphaned]

    @Test(arguments: states)
    func theDotAndWhetherItRunsAreTheCoresForTheSameState(_ state: JobState) {
        let row = row(state, exitCode: state == .failed ? 3 : nil)
        #expect(row.dot == processDot(for: processState(state)))
        #expect(row.isRunning == processIsRunning(for: processState(state)))
    }

    @Test(arguments: states)
    func eachStateSaysWhatItOffers(_ state: JobState) {
        let row = row(state, exitCode: state == .failed ? 3 : nil)
        switch state {
        case .running, .starting, .stopping:
            #expect(row.isRunning && !row.canStart && !row.isOrphaned)
        case .orphaned:
            #expect(row.isRunning && !row.canStart && row.isOrphaned)
        case .idle, .finished, .failed:
            #expect(!row.isRunning && row.canStart && !row.isOrphaned)
        }
        #expect((row.failureText != nil) == (state == .failed))
    }

    @Test func aFailedRowSaysItsExitCode() {
        #expect(row(.failed, exitCode: 2).failureText == "Failed (exit 2)")
        #expect(row(.failed, exitCode: -1).failureText == "Failed (exit -1)")
        // A server that sent no code still says it failed.
        #expect(row(.failed).failureText == "Failed")
    }

    // MARK: The checks that ask for action

    @Test func theChecksNeedingActionAreThoseThatSaySoInOrder() {
        let workspace = JobWorkspace(workspace: UUID(), checks: [
            JobRow(name: "lock", state: .finished, actionNeeded: true, message: "run composer install",
                   detail: "composer.lock changed"),
            JobRow(name: "clean", state: .finished, actionNeeded: false),
            JobRow(name: "never", state: .idle),
            // Still running, with the verdict of its last run: drawn as it is carried.
            JobRow(name: "deps", state: .running, actionNeeded: true, message: "npm ci"),
        ])
        #expect(workspace.checksNeedingAction.map(\.name) == ["lock", "deps"])
        #expect(workspace.checksNeedingAction.first?.detail == "composer.lock changed")
        #expect(JobWorkspace(workspace: UUID()).checksNeedingAction.isEmpty)
    }

    // MARK: What a card compares

    @Test func whatACardDrawsLeavesOutWhereALogEnds() {
        let id = UUID()
        let base = JobWorkspace(workspace: id, processes: [row(.running)],
                                tests: [JobRow(name: "unit", state: .idle, logEnd: 4)],
                                checks: [JobRow(name: "lock", state: .finished, logEnd: 9)])
        var wrote = base
        wrote.processes[0].logEnd = 500
        wrote.tests[0].logEnd = 40
        wrote.checks[0].logEnd = 90
        #expect(wrote.drawn == base.drawn)
        var stopped = base
        stopped.processes[0].state = .finished
        #expect(stopped.drawn != base.drawn)
        #expect(base.drawn.processes.map(\.name) == ["npm"])
    }

    // MARK: What a process row offers

    @Test func aProcessRowAtRestOffersStartAndARunningOneStopAndRestart() {
        for state in [JobState.idle, .finished, .failed] {
            #expect(JobRowMenus.processButtons(row(state)) == [.start, .openLog])
        }
        for state in [JobState.running, .starting, .stopping] {
            #expect(JobRowMenus.processButtons(row(state)) == [.stop, .restart, .openLog])
        }
        for state in [JobState.idle, .running, .failed] {
            #expect(JobRowMenus.process(row(state), copiesId: true)
                == [.start, .stop, .restart, .kill, .separator, .openLog, .clearLog, .copyId])
        }
    }

    /// The serving Mac answers `invalid` to a start or a restart of an orphan, so its
    /// row offers neither.
    @Test func anOrphanedRowOffersNeitherStartNorRestart() {
        let orphan = row(.orphaned)
        #expect(JobRowMenus.processButtons(orphan) == [.stop, .openLog])
        #expect(JobRowMenus.process(orphan, copiesId: true)
            == [.stop, .kill, .separator, .openLog, .clearLog, .copyId])
    }

    /// Copy ID for agent is this Mac's section's only.
    @Test func copyIdIsOfferedOnlyWhereTheSectionCopiesIt() {
        #expect(!JobRowMenus.process(row(.running), copiesId: false).contains(.copyId))
        #expect(!JobRowMenus.test(row(.running), copiesId: false).contains(.copyId))
        #expect(JobRowMenus.test(row(.idle), copiesId: true).last == .copyId)
    }

    // MARK: What a test button offers

    @Test func aTestOffersCancelOnlyWhileItRuns() {
        for state in [JobState.idle, .finished, .failed] {
            #expect(JobRowMenus.test(row(state), copiesId: false) == [.run, .separator, .openLog, .clearLog])
        }
        for state in [JobState.running, .starting, .stopping, .orphaned] {
            #expect(JobRowMenus.test(row(state), copiesId: false)
                == [.run, .cancel, .separator, .openLog, .clearLog])
        }
    }

    // MARK: No start for a row that runs

    /// Start in a process's menu, a click on a test's button and Run on a check send
    /// nothing for a row that runs, as the old views did, rather than a request the
    /// serving Mac refuses.
    @Test(arguments: states)
    func onlyARowAtRestIsStarted(_ state: JobState) {
        var started = 0
        row(state).whenStartable { started += 1 }
        #expect(started == (row(state).canStart ? 1 : 0))
        #expect((started == 1) == [.idle, .finished, .failed].contains(state))
    }

    // MARK: What a card compares with live rows

    @Test func theShapeLeavesOutTheStateOfProcessesAndTestsButNotTheirListOrTheChecks() {
        let base = JobWorkspace(workspace: UUID(),
                                processes: [JobRow(name: "npm", state: .running, kind: "long_running", logEnd: 2),
                                            JobRow(name: "queue", state: .idle, kind: "daemon")],
                                tests: [JobRow(name: "unit", state: .idle), JobRow(name: "e2e", state: .idle)],
                                checks: [JobRow(name: "lock", state: .finished, actionNeeded: false)])
        var same = base
        same.processes[0].state = .failed
        same.processes[0].exitCode = 1
        same.processes[0].logEnd = 90
        same.processes[1].state = .orphaned
        same.tests[0].state = .running
        same.tests[1].state = .failed
        same.tests[1].exitCode = 2
        #expect(same.shape == base.shape)

        var changes: [JobWorkspace] = []
        var next = base
        next.processes.append(JobRow(name: "vite", state: .idle))
        changes.append(next)
        next = base
        next.processes.removeLast()
        changes.append(next)
        next = base
        next.processes[1].name = "worker"
        changes.append(next)
        next = base
        next.processes.reverse()
        changes.append(next)
        next = base
        next.processes[1].kind = "long_running"
        changes.append(next)
        next = base
        next.tests.reverse()
        changes.append(next)
        next = base
        next.tests.removeLast()
        changes.append(next)
        next = base
        next.checks[0].state = .running
        changes.append(next)
        next = base
        next.checks[0].actionNeeded = true
        next.checks[0].message = "run composer install"
        changes.append(next)
        for change in changes {
            #expect(change.shape != base.shape)
        }
        // A check's log moving is not a change either.
        next = base
        next.checks[0].logEnd = 40
        #expect(next.shape == base.shape)
    }
}
