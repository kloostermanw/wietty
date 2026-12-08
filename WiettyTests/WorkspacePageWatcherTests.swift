import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// What the window tells the router about the workspaces each section lists. The rule is
/// the safety of "a workspace left": a store that is not connected lists nothing, and
/// that is not a removal.
@MainActor
@Suite struct WorkspacePageWatcherTests {
    private func workspace(_ name: String) -> Workspace {
        Workspace(id: UUID(), name: name, terminals: [], path: "/tmp/\(name)")
    }

    @Test func aStoreThatIsNotConnectedListsNothing() {
        let served = ServedStore()
        #expect(WorkspacePageWatcher.listed(local: served.store, remotes: [:]).isEmpty)
    }

    @Test func aConnectedLocalStoreListsItsWorkspacesUnderLocal() async {
        let served = ServedStore()
        let api = workspace("api")
        await served.connect([api])
        #expect(WorkspacePageWatcher.listed(local: served.store, remotes: [:]) == [.local: [api.id]])
    }

    @Test func eachConnectedRemoteStoreListsUnderItsConnectionAndAnUnconnectedOneNotAtAll() async {
        let local = ServedStore()
        let connected = ServedStore()
        let idle = ServedStore()
        let web = workspace("web")
        await connected.connect([web])
        let one = UUID(), two = UUID()
        let listed = WorkspacePageWatcher.listed(local: local.store,
                                                 remotes: [one: connected.store, two: idle.store])
        #expect(listed == [.connection(one): [web.id]])
    }

    /// The read that decides it happens inside `listed`, so whoever calls it (the
    /// modifier's body) is the one observing the stores, and a change of the workspaces
    /// is seen there.
    @Test func readingTheListingObservesTheStoresWorkspaces() async {
        let served = ServedStore()
        await served.connect([workspace("api")])
        let fired = Fired()
        withObservationTracking {
            _ = WorkspacePageWatcher.listed(local: served.store, remotes: [:])
        } onChange: { fired.value = true }
        await served.send([workspace("api"), workspace("web")])
        #expect(fired.value)
    }

    private final class Fired: @unchecked Sendable { var value = false }
}
