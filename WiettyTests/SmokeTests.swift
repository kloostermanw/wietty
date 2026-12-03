import AppKit
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

@Suite struct SmokeTests {
    @Test func sanity() {
        #expect(1 + 1 == 2)
    }

    @MainActor
    @Test func workspaceCardViewRendersExpanded() {
        let result = renderWorkspaceCard(collapsed: false)
        #expect(result != nil)
    }

    @MainActor
    @Test func workspaceCardViewRendersCollapsed() {
        let result = renderWorkspaceCard(collapsed: true)
        #expect(result != nil)
    }

    /// Exercises the Issue/PR line's branch-name fallback: when `gitInfo` has a
    /// branch but no issue number, the card renders the branch as plain text.
    @MainActor
    @Test func workspaceCardViewRendersBranchFallback() {
        let gitInfo = GitInfo(
            branch: "feature/issue-20",
            behind: 0,
            ahead: 0,
            hasUpstream: false,
            issueNumber: nil,
            prNumber: nil
        )
        let result = renderWorkspaceCard(collapsed: false, gitInfo: gitInfo)
        #expect(result != nil)
    }

    /// Exercises the Issue/PR line's pill path: when `gitInfo` carries an issue and
    /// PR number, the card renders the filled pills instead of the branch fallback.
    @MainActor
    @Test func workspaceCardViewRendersIssuePRPills() {
        let gitInfo = GitInfo(
            branch: "feature/issue-20",
            behind: 0,
            ahead: 0,
            hasUpstream: false,
            issueNumber: 20,
            prNumber: 21
        )
        let result = renderWorkspaceCard(collapsed: false, gitInfo: gitInfo)
        #expect(result != nil)
    }

    /// Builds a `WorkspaceCardView` for a workspace with one terminal (so the
    /// collapsible `children` section has content) and no-op actions, then forces
    /// an actual render pass via `ImageRenderer` so construction/wiring crashes in
    /// the whole view tree (including terminal rows) would surface here.
    ///
    /// The git state goes through the encoder the local section's models are made
    /// with, so the card is handed what a `GitInfo` becomes.
    @MainActor
    private func renderWorkspaceCard(collapsed: Bool, gitInfo: GitInfo? = nil) -> NSImage? {
        let workspace = Workspace(
            id: UUID(),
            name: "wietty-smoke-project",
            terminals: [
                TerminalRow(id: UUID(), session: "sess-A", label: "Terminal 1",
                            kind: RowKind.terminal, running: false, exited: false,
                            needsAttention: false)
            ],
            git: gitInfo.map(ControlStateEncoder.git)
        )

        let view = WorkspaceCardView(
            workspace: workspace,
            collapsed: collapsed,
            actions: .everything(),
            // A store that manages, the only kind whose card can be collapsed.
            management: WorkspaceCardActions(canManage: true, canResetName: false,
                                             groups: [], currentGroup: nil),
            onToggleCollapsed: {}
        )
        .frame(width: 320)

        let renderer = ImageRenderer(content: view)
        return renderer.nsImage
    }
}
