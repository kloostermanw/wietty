import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// Minimal `GitInfoProviding` fake for the round trip test below. Distinct from
/// `GitStoreTests.FakeGitInfoProvider` (which hardcodes owner and repo to nil) because
/// this test needs `issueURL` and `prURL` to actually resolve, which requires a non nil
/// owner and repo.
private final class RoundTripGitInfoProvider: GitInfoProviding, @unchecked Sendable {
    var sync: GitSync
    var prNumber: Int?
    var checks: ChecksSummary?

    init(sync: GitSync, prNumber: Int?, checks: ChecksSummary?) {
        self.sync = sync
        self.prNumber = prNumber
        self.checks = checks
    }

    func gitSync(for folder: URL) async -> GitSync? { sync }
    func pullRequestNumber(for folder: URL, branch: String) async -> Int? { prNumber }
    func ciChecks(for folder: URL, prNumber: Int) async -> ChecksSummary? { checks }
}

@MainActor
@Suite struct RemoteProjectAdapterTests {

    // MARK: - Mapping onto the control channel's models

    /// Every field of a `RemoteWorkspace`, and where it lands in the model.
    @Test func mapsWorkspacesSessionsAndGitOntoTheModels() throws {
        let wsId = UUID()
        let sessionId = UUID()
        let workspace = RemoteWorkspace(
            id: wsId,
            name: "demo",
            sessions: [RemoteSession(id: sessionId, sessionId: "s1", label: "shell",
                                     kind: .claude, isRunning: true, needsAttention: true,
                                     jobName: "vim")],
            git: RemoteGit(branch: "main", ahead: 1, behind: 3, hasUpstream: true,
                           base: RemoteBase(ahead: 4, behind: 2),
                           issueNumber: 29, prNumber: 42,
                           issueURL: URL(string: "https://example.test/issues/29"),
                           prURL: URL(string: "https://example.test/pull/42"),
                           checks: RemoteChecks(passing: 2, failing: 5, cancelled: 6,
                                                skipped: 7, pending: 1, summary: ""))
        )

        let out = RemoteProjectAdapter.workspaces([workspace])

        #expect(out.count == 1)
        let mapped = try #require(out.first)
        #expect(mapped.id == wsId)
        #expect(mapped.name == "demo")
        #expect(mapped.terminals == [
            TerminalRow(id: sessionId, session: "s1", label: "shell", kind: "claude",
                        running: true, exited: false, needsAttention: true, jobName: "vim")
        ])

        let git = try #require(mapped.git)
        #expect(git.branch == "main")
        #expect(git.ahead == 1)
        #expect(git.behind == 3)
        #expect(git.hasUpstream)
        #expect(git.hasBase)
        #expect(git.baseAhead == 4)
        #expect(git.baseBehind == 2)
        #expect(git.issueNumber == 29)
        #expect(git.prNumber == 42)
        #expect(git.issueURL == URL(string: "https://example.test/issues/29"))
        #expect(git.prURL == URL(string: "https://example.test/pull/42"))
        let checks = try #require(git.checks)
        #expect(checks.passing == 2)
        #expect(checks.failing == 5)
        #expect(checks.cancelled == 6)
        #expect(checks.skipped == 7)
        #expect(checks.pending == 1)
    }

    @Test func aTerminalSessionMapsToATerminalRow() throws {
        let out = RemoteProjectAdapter.workspaces([
            RemoteWorkspace(id: UUID(), name: "demo",
                            sessions: [RemoteSession(id: UUID(), sessionId: "s1", label: "shell",
                                                     kind: .terminal, isRunning: true)])
        ])
        #expect(try #require(out.first?.terminals.first).kind == RowKind.terminal)
    }

    @Test func aWorkspaceWithNoGitHasNoGitState() {
        let id = UUID()
        let out = RemoteProjectAdapter.workspaces([RemoteWorkspace(id: id, name: "demo")])
        #expect(out.count == 1)
        #expect(out.first?.id == id)
        #expect(out.first?.git == nil)
    }

    @Test func noBaseLeavesHasBaseFalse() throws {
        let out = RemoteProjectAdapter.workspaces([
            RemoteWorkspace(id: UUID(), name: "demo",
                            git: RemoteGit(branch: "main", ahead: 0, behind: 0, hasUpstream: false))
        ])
        let git = try #require(out.first?.git)
        #expect(git.hasBase == false)
        #expect(git.baseAhead == 0)
        #expect(git.baseBehind == 0)
        #expect(git.checks == nil)
    }

    /// The card draws a row as stopped (play, no stop and restart) when it is not
    /// running, and dims an agent row that has exited.
    @Test func aRowWithNoSessionIsNotRunningWhateverTheServingInstanceSays() throws {
        let out = RemoteProjectAdapter.workspaces([
            RemoteWorkspace(id: UUID(), name: "demo",
                            sessions: [RemoteSession(id: UUID(), sessionId: "", label: "shell",
                                                     kind: .terminal, isRunning: true,
                                                     needsAttention: false, jobName: nil)])
        ])
        let row = try #require(out.first?.terminals.first)
        #expect(row.running == false)
        #expect(row.exited)
        #expect(row.session.isEmpty)
    }

    @Test func aNotRunningSessionMapsToExited() throws {
        let out = RemoteProjectAdapter.workspaces([
            RemoteWorkspace(id: UUID(), name: "demo",
                            sessions: [RemoteSession(id: UUID(), sessionId: "s1", label: "shell")])
        ])
        let row = try #require(out.first?.terminals.first)
        #expect(row.running == false)
        #expect(row.exited)
    }

    @Test func aSessionWithNoAttentionAndNoJobCarriesNeither() throws {
        let out = RemoteProjectAdapter.workspaces([
            RemoteWorkspace(id: UUID(), name: "demo",
                            sessions: [RemoteSession(id: UUID(), sessionId: "s1", label: "shell")])
        ])
        let row = try #require(out.first?.terminals.first)
        #expect(row.needsAttention == false)
        #expect(row.jobName == nil)
    }

    /// What the old adapter did not hand the card, this one does not either, so a
    /// remote card is drawn as it was: no uncommitted count, and the two ahead and
    /// behind rows labelled "base" and "origin/<branch>" for want of the real names.
    /// `RemoteGit` has the count and has no ref names at all. All three arrive with
    /// the control channel's own state in task 10.
    @Test func whatARemoteCardNeverDrewIsStillNotHandedOn() throws {
        let out = RemoteProjectAdapter.workspaces([
            RemoteWorkspace(id: UUID(), name: "demo",
                            git: RemoteGit(branch: "main", ahead: 1, behind: 0, hasUpstream: true,
                                           base: RemoteBase(ahead: 1, behind: 1), uncommitted: 7))
        ])
        let git = try #require(out.first?.git)
        #expect(git.uncommitted == 0)
        #expect(git.upstreamRef == nil)
        #expect(git.baseRef == nil)
    }

    /// The checks line is worded on this Mac from the counts, as the card worded it
    /// before, whatever line the other Mac sent along.
    @Test func theChecksLineIsWordedFromTheCounts() throws {
        let out = RemoteProjectAdapter.workspaces([
            RemoteWorkspace(id: UUID(), name: "demo",
                            git: RemoteGit(branch: "main", ahead: 0, behind: 0, hasUpstream: false,
                                           checks: RemoteChecks(passing: 3, failing: 1, cancelled: 0,
                                                                skipped: 2, pending: 1,
                                                                summary: "worded elsewhere")))
        ])
        let checks = try #require(out.first?.git?.checks)
        #expect(checks.summary == ChecksSummary(passing: 3, failing: 1, cancelled: 0,
                                                skipped: 2, pending: 1).summaryText)
    }

    // MARK: - Round trip: WorkspaceSerializer -> package decoder -> adapter
    //
    // Builds a real `ProjectStore`, serializes it with the server's
    // `WorkspaceSerializer` (the actual producer used by `RemoteServer`), and decodes the
    // result back through the package. This is the test that catches a key rename on
    // either side: the package's DTOs only work if their property names line up with
    // `WorkspaceSerializer`'s emitted keys, and this fails loudly if they ever drift.

    @Test func roundTripsThroughSerializerAndPackageDecoder() async throws {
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
        let remote = try #require(RemoteSnapshotDecoder.decode(snapshotText: envelope.encodedString()))
        let decoded = RemoteProjectAdapter.workspaces(remote)

        #expect(decoded.count == 1)
        let decodedWorkspace = try #require(decoded.first)
        #expect(decodedWorkspace.id == project.id)
        #expect(decodedWorkspace.name == project.name)
        #expect(decodedWorkspace.terminals.count == 1)
        let decodedRow = try #require(decodedWorkspace.terminals.first)
        #expect(decodedRow.id == ref.id)
        #expect(decodedRow.session == ref.sessionId)
        #expect(decodedRow.label == ref.label)
        #expect(decodedRow.kind == RowKind.claude)

        let expected = try #require(store.gitInfo[project.id])
        let gitInfo = try #require(decodedWorkspace.git)
        #expect(gitInfo.branch == expected.branch)
        #expect(gitInfo.ahead == expected.ahead)
        #expect(gitInfo.behind == expected.behind)
        #expect(gitInfo.hasUpstream == expected.hasUpstream)
        #expect(gitInfo.baseAhead == expected.baseAhead)
        #expect(gitInfo.baseBehind == expected.baseBehind)
        #expect(gitInfo.hasBase == expected.hasBase)
        #expect(gitInfo.issueNumber == expected.issueNumber)
        #expect(gitInfo.prNumber == expected.prNumber)
        #expect(gitInfo.issueURL == expected.issueURL)
        #expect(expected.issueURL != nil) // sanity: the field under test is actually populated
        #expect(gitInfo.prURL == expected.prURL)
        #expect(expected.prURL != nil)
        let expectedChecks = try #require(expected.checks)
        #expect(gitInfo.checks == GitChecks(
            passing: expectedChecks.passing, failing: expectedChecks.failing,
            cancelled: expectedChecks.cancelled, skipped: expectedChecks.skipped,
            pending: expectedChecks.pending, summary: expectedChecks.summaryText))

        #expect(decodedRow.running)
        #expect(decodedRow.exited == false)
        #expect(decodedRow.needsAttention)
        #expect(decodedRow.jobName == "2.1.203")
    }
}
