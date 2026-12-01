import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

@MainActor
@Suite struct WorkspaceSerializerTests {
    @Test func serializesGitInfoBuckets() {
        let info = GitInfo(branch: "feature/x", behind: 1, ahead: 2, hasUpstream: true,
                           issueNumber: 42, prNumber: 7,
                           checks: ChecksSummary(passing: 3, failing: 1, cancelled: 0, skipped: 0, pending: 2))
        let json = WorkspaceSerializer.git(info)
        guard case let .object(m) = json else { Issue.record("expected object"); return }
        #expect(m["branch"] == .string("feature/x"))
        #expect(m["ahead"] == .int(2))
        #expect(m["issue_number"] == .int(42))
        guard case let .object(checks)? = m["checks"] else { Issue.record("expected checks"); return }
        #expect(checks["failing"] == .int(1))
        #expect(checks["pending"] == .int(2))
    }

    /// The uncommitted count rides in the `git` object for remote clients. Issue #81.
    @Test func serializesUncommittedCount() {
        var info = GitInfo(branch: "develop", behind: 0, ahead: 0, hasUpstream: true)
        info.uncommitted = 10
        guard case let .object(m) = WorkspaceSerializer.git(info) else { Issue.record("expected object"); return }
        #expect(m["uncommitted"] == .int(10))
    }

    /// A clean tree omits the key, as the other conditional keys are omitted.
    @Test func omitsUncommittedWhenClean() {
        let info = GitInfo(branch: "develop", behind: 0, ahead: 0, hasUpstream: true)
        guard case let .object(m) = WorkspaceSerializer.git(info) else { Issue.record("expected object"); return }
        #expect(m["uncommitted"] == nil)
    }

    @Test func serializesTerminal() {
        let ref = TerminalRef(label: "shell", sessionId: "s1", kind: .terminal, slot: "0")
        let json = WorkspaceSerializer.terminal(ref, projectId: UUID(), projectName: "demo",
                                                displayLabel: ref.displayName,
                                                runState: .running, needsAttention: true, jobName: "vim")
        guard case let .object(m) = json else { Issue.record("expected object"); return }
        #expect(m["session_id"] == .string("s1"))
        #expect(m["kind"] == .string("terminal"))
        #expect(m["run_state"] == .string("running"))
        #expect(m["needs_attention"] == .bool(true))
        #expect(m["job_name"] == .string("vim"))
    }

    /// The wire label carries the composed display name, so the prefix shows on every
    /// client rather than only in this app's sidebar. See issue #37.
    @Test func terminalLabelCarriesThePrefix() {
        let ref = TerminalRef(label: "Claude 5", sessionId: "s1", kind: .claude, slot: "Claude 5",
                              prefix: "[default]")
        let json = WorkspaceSerializer.terminal(ref, projectId: UUID(), projectName: "demo",
                                                displayLabel: ref.displayName,
                                                runState: .running, needsAttention: false, jobName: nil)
        guard case let .object(m) = json else { Issue.record("expected object"); return }
        #expect(m["label"] == .string("[default] Claude 5"))
    }

    /// A live agent-reported title reaches the wire, so a client shows the same name
    /// this app's sidebar does rather than the stored base label. Issue #60.
    @Test func terminalLabelReflectsTheLiveOverride() {
        let ref = TerminalRef(label: "Claude 5", sessionId: "s1", kind: .claude, slot: "Claude 5")
        let json = WorkspaceSerializer.terminal(ref, projectId: UUID(), projectName: "demo",
                                                displayLabel: "running tests",
                                                runState: .running, needsAttention: false, jobName: nil)
        guard case let .object(m) = json else { Issue.record("expected object"); return }
        #expect(m["label"] == .string("running tests"))
    }
}

/// Minimal `GitInfoProviding` fake for the round trip below. Distinct from
/// `GitStoreTests.FakeGitInfoProvider` (which hardcodes owner and repo to nil) because
/// this test needs `issueURL` and `prURL` to actually resolve, which requires a non nil
/// owner and repo.
private final class RoundTripGitInfoProvider: GitInfoProviding, @unchecked Sendable {
    let sync: GitSync
    let prNumber: Int?
    let checks: ChecksSummary?

    init(sync: GitSync, prNumber: Int?, checks: ChecksSummary?) {
        self.sync = sync
        self.prNumber = prNumber
        self.checks = checks
    }

    func gitSync(for folder: URL) async -> GitSync? { sync }
    func pullRequestNumber(for folder: URL, branch: String) async -> Int? { prNumber }
    func ciChecks(for folder: URL, prNumber: Int) async -> ChecksSummary? { checks }
}

/// The old control socket's snapshot, from this app's `WorkspaceSerializer` through
/// the package's `RemoteSnapshotDecoder`.
///
/// This app no longer reads that snapshot, but it still serves it, to the iPad, until
/// the old protocol is removed. This is the one test that catches a key renamed on
/// either side: the package's decoder only works if its names line up with the keys
/// the serializer emits. It goes with the old socket.
@MainActor
@Suite struct OldSnapshotRoundTripTests {
    @Test func theServedSnapshotDecodesInThePackage() async throws {
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let provider = RoundTripGitInfoProvider(
            sync: GitSync(branch: "feature/round-trip", behind: 2, ahead: 5, hasUpstream: true,
                          upstreamRef: "origin/feature/round-trip", baseAhead: 1, baseBehind: 3,
                          hasBase: true, baseRef: "main", owner: "acme", repo: "widgets",
                          issueNumber: 29),
            prNumber: 42,
            checks: ChecksSummary(passing: 3, failing: 1, cancelled: 0, skipped: 2, pending: 1)
        )
        let store = ProjectStore(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                 service: FakeTerminalService(), gitProvider: provider)
        store.addProject(url: folder)
        let project = store.projects[0]

        await store.refreshAllGitInfo()

        let ref = try await store.openSessionThrowing(for: project, kind: .claude)
        store.handle(.job(sessionId: ref.sessionId, jobName: "2.1.203")) // claude version string: running
        store.handle(.bell(sessionId: ref.sessionId))

        let workspacesValue = WorkspaceSerializer(store: store).workspaces()
        guard case let .object(members) = workspacesValue, let list = members["workspaces"] else {
            Issue.record("WorkspaceSerializer did not produce a workspaces array")
            return
        }
        // Same envelope shape RemoteServer's /control socket sends.
        let envelope = JSONValue.object(["type": .string("snapshot"), "workspaces": list])
        let decoded = try #require(RemoteSnapshotDecoder.decode(snapshotText: envelope.encodedString()))

        #expect(decoded.count == 1)
        let workspace = try #require(decoded.first)
        #expect(workspace.id == project.id)
        #expect(workspace.name == project.name)
        #expect(workspace.sessions.count == 1)
        let session = try #require(workspace.sessions.first)
        #expect(session.id == ref.id)
        #expect(session.sessionId == ref.sessionId)
        #expect(session.label == ref.label)
        #expect(session.kind == .claude)
        #expect(session.isRunning)
        #expect(session.needsAttention)
        #expect(session.jobName == "2.1.203")

        let expected = try #require(store.gitInfo[project.id])
        let git = try #require(workspace.git)
        #expect(git.branch == expected.branch)
        #expect(git.ahead == expected.ahead)
        #expect(git.behind == expected.behind)
        #expect(git.hasUpstream == expected.hasUpstream)
        #expect(git.base == RemoteBase(ahead: expected.baseAhead, behind: expected.baseBehind))
        #expect(expected.hasBase)
        #expect(git.issueNumber == expected.issueNumber)
        #expect(git.prNumber == expected.prNumber)
        #expect(git.issueURL == expected.issueURL)
        #expect(expected.issueURL != nil) // sanity: the field under test is actually populated
        #expect(git.prURL == expected.prURL)
        #expect(expected.prURL != nil)
        let expectedChecks = try #require(expected.checks)
        let checks = try #require(git.checks)
        #expect(checks.passing == expectedChecks.passing)
        #expect(checks.failing == expectedChecks.failing)
        #expect(checks.cancelled == expectedChecks.cancelled)
        #expect(checks.skipped == expectedChecks.skipped)
        #expect(checks.pending == expectedChecks.pending)
    }
}
