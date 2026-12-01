import Foundation
import WiettyCore
import WiettyShared

/// Maps the old protocol's `RemoteWorkspace` values onto the control channel's
/// models, so `WorkspaceCardView` draws a workspace of another Mac from the same
/// `Workspace`, `TerminalRow` and `GitState` it draws a local one from.
///
/// TEMPORARY. Task 10 puts a remote section on a `WorkspaceStore`, which receives
/// these models from the other Mac as they are, and this file goes with
/// `RemoteSectionView`. Until then the mapping keeps a remote card as it was drawn
/// before: what the old adapter did not hand the card, this does not hand it either.
enum RemoteProjectAdapter {
    static func workspaces(_ workspaces: [RemoteWorkspace]) -> [Workspace] {
        workspaces.map { workspace in
            Workspace(id: workspace.id, name: workspace.name,
                      terminals: workspace.sessions.map(row),
                      git: workspace.git.map(git))
        }
    }

    private static func row(_ session: RemoteSession) -> TerminalRow {
        // A row with no session cannot be running, whatever the serving instance
        // says: it answers "running" for every row it has no job for, which
        // includes a row never opened and every row after a relaunch. Drawn as
        // running, such a row would offer stop and restart, which name a session
        // and can only answer 404; drawn as exited it offers play, whose activate
        // is what opens it.
        let running = session.isRunning && !session.sessionId.isEmpty
        // The old wire carries one of the two questions, so `exited` is the other's
        // opposite here. On the control channel they are answered apart.
        return TerminalRow(id: session.id, session: session.sessionId, label: session.label,
                           kind: session.kind.rawValue, running: running, exited: !running,
                           needsAttention: session.needsAttention, jobName: session.jobName)
    }

    private static func git(_ git: RemoteGit) -> GitState {
        GitState(branch: git.branch, ahead: git.ahead, behind: git.behind,
                 hasUpstream: git.hasUpstream,
                 // The old wire does not say what the counts are against, so the card
                 // labels the rows "origin/<branch>" and "base", as it did.
                 upstreamRef: nil,
                 hasBase: git.base != nil, baseRef: nil,
                 baseAhead: git.base?.ahead ?? 0, baseBehind: git.base?.behind ?? 0,
                 // Not handed on, though `RemoteGit` has it: the old adapter did not,
                 // so a remote card has never drawn the count. It appears with task 10,
                 // together with the real names of the two refs.
                 uncommitted: 0,
                 issueNumber: git.issueNumber, issueURLString: git.issueURL?.absoluteString,
                 prNumber: git.prNumber, prURLString: git.prURL?.absoluteString,
                 checks: git.checks.map(checks))
    }

    private static func checks(_ checks: RemoteChecks) -> GitChecks {
        // The line is worded here from the counts, as the card worded it before, and
        // not taken from `RemoteChecks.summary`. The two differ only when the other
        // Mac runs a version that words it differently.
        let wording = ChecksSummary(passing: checks.passing, failing: checks.failing,
                                    cancelled: checks.cancelled, skipped: checks.skipped,
                                    pending: checks.pending).summaryText
        return GitChecks(passing: checks.passing, failing: checks.failing,
                         cancelled: checks.cancelled, skipped: checks.skipped,
                         pending: checks.pending, summary: wording)
    }
}
