import Testing
import Foundation
@testable import Wietty

/// The remote sidebar's per workspace card collapse: which key it is stored
/// under, and that a card nobody has touched starts collapsed.
@MainActor
@Suite struct RemoteCardCollapseTests {
    private let connectionA = UUID()
    private let connectionB = UUID()
    private let workspace = UUID()

    /// The stored shape, pinned rather than only described. This string is a
    /// `UserDefaults` key: change its prefix, its separator or the order of the two
    /// ids and every card anyone ever expanded is forgotten on the next launch, with
    /// nothing else in the app to notice it happened.
    @Test func keyHasTheStoredShape() {
        #expect(WorkspaceSectionView.cardKey(connectionId: connectionA, workspaceId: workspace)
                == "remote-card-\(connectionA.uuidString)-\(workspace.uuidString)")
    }

    @Test func keyIsScopedToConnectionAndWorkspace() {
        let a = WorkspaceSectionView.cardKey(connectionId: connectionA, workspaceId: workspace)
        let b = WorkspaceSectionView.cardKey(connectionId: connectionB, workspaceId: workspace)
        #expect(a != b)
        #expect(a.contains(connectionA.uuidString))
        #expect(a.contains(workspace.uuidString))
    }

    @Test func untouchedCardStartsCollapsed() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let state = SectionCollapseState(defaults: defaults)
        let key = WorkspaceSectionView.cardKey(connectionId: connectionA, workspaceId: workspace)
        #expect(state.isCollapsed(key, default: true) == true)
    }

    @Test func expandingSurvivesRelaunch() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let key = WorkspaceSectionView.cardKey(connectionId: connectionA, workspaceId: workspace)
        SectionCollapseState(defaults: defaults).setCollapsed(key, false)
        #expect(SectionCollapseState(defaults: defaults).isCollapsed(key, default: true) == false)
    }

    /// Two connections serving a workspace with the same id (the same folder
    /// cloned onto two Macs) keep separate collapse flags.
    @Test func connectionsDoNotShareOneFlag() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let state = SectionCollapseState(defaults: defaults)
        state.setCollapsed(WorkspaceSectionView.cardKey(connectionId: connectionA, workspaceId: workspace), false)
        #expect(state.isCollapsed(WorkspaceSectionView.cardKey(connectionId: connectionB,
                                                           workspaceId: workspace),
                                 default: true) == true)
    }
}
