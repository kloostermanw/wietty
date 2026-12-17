import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// The group picker's shape and the section filter are facts about the app, so they
/// live in a pure type asserted in CI rather than only being checkable by opening a
/// menu, the same split `WorkspaceMenu` uses. Both read a store's `groups` part, the
/// server's (D3).
@Suite struct WorkspaceGroupMenuTests {
    private let work = GroupItem(id: UUID(), name: "Work")
    private let home = GroupItem(id: UUID(), name: "Home")

    private func workspace(_ name: String, group: UUID?) -> Workspace {
        Workspace(id: UUID(), name: name, terminals: [], group: group)
    }

    /// "All" leads the menu and is the checked one when no group is selected.
    @Test func allLeadsAndIsSelectedWhenNothingIsActive() {
        let items = WorkspaceGroupMenu.items(groups: [work, home], selected: nil)
        #expect(items.first?.id == nil)
        #expect(items.first?.title == "All")
        #expect(items.first?.isSelected == true)
    }

    /// Each group follows "All" in the server's order, and the selected one is the
    /// only checked entry.
    @Test func groupsFollowAllInOrderWithTheActiveOneChecked() {
        let items = WorkspaceGroupMenu.items(groups: [work, home], selected: home.id)
        #expect(items.map(\.title) == ["All", "Work", "Home"])
        #expect(items.filter(\.isSelected).map(\.id) == [home.id])
    }

    /// All shows every workspace.
    @Test func allShowsEveryWorkspace() {
        let workspaces = [workspace("a", group: work.id), workspace("b", group: nil)]
        #expect(WorkspaceGroupMenu.visibleIds(workspaces, selected: nil) == Set(workspaces.map(\.id)))
    }

    /// A selected group shows only its members. An unfiled workspace is not one of
    /// them, so it shows only under "All".
    @Test func aSelectedGroupShowsOnlyItsMembers() {
        let inWork = workspace("a", group: work.id)
        let unfiled = workspace("b", group: nil)
        let atHome = workspace("c", group: home.id)
        #expect(WorkspaceGroupMenu.visibleIds([inWork, unfiled, atHome], selected: work.id) == [inWork.id])
    }

    /// A selected group with no workspaces shows none.
    @Test func aSelectedGroupWithNoWorkspacesShowsNone() {
        let workspaces = [workspace("a", group: nil), workspace("b", group: home.id)]
        #expect(WorkspaceGroupMenu.visibleIds(workspaces, selected: work.id).isEmpty)
    }
}

/// What a section draws of its store's workspaces: those of its own selected group,
/// in the served order, for this Mac's section and another's alike (D3).
@Suite struct SectionGroupFilterTests {
    private let work = GroupItem(id: UUID(), name: "Work")

    private func workspace(_ name: String, group: UUID? = nil) -> Workspace {
        Workspace(id: UUID(), name: name, terminals: [], group: group)
    }

    /// A Mac of 2.1.0 sends no `groups` part: no filter at all.
    @Test func aStoreWithoutAGroupsPartShowsEverything() {
        let served = [workspace("c", group: work.id), workspace("a"), workspace("b")]
        #expect(WorkspaceSectionView.shown(served, groups: nil) == served)
    }

    @Test func allShowsEverythingInTheServedOrder() {
        let served = [workspace("c"), workspace("a", group: work.id), workspace("b")]
        #expect(WorkspaceSectionView.shown(served, groups: GroupList(groups: [work])) == served)
    }

    @Test func aGroupHidesTheOthersAndKeepsTheOrder() {
        let served = [workspace("c", group: work.id), workspace("a"), workspace("b", group: work.id)]
        let groups = GroupList(groups: [work], selected: work.id)
        #expect(WorkspaceSectionView.shown(served, groups: groups).map(\.name) == ["c", "b"])
    }
}

/// The app menu's Group submenu, on this Mac's section's store.
@MainActor
@Suite struct GroupCommandTests {
    private let work = GroupItem(id: UUID(), name: "Work")
    private let home = GroupItem(id: UUID(), name: "Home")

    /// The items are the local store's groups, with its selection checked.
    @Test func theItemsAreTheLocalStoresGroups() async {
        let served = ServedStore()
        await served.connect([])
        #expect(GroupCommand.items(of: served.store).map(\.title) == ["All"])
        await served.send(groups: GroupList(groups: [work, home], selected: home.id))
        let items = GroupCommand.items(of: served.store)
        #expect(items.map(\.title) == ["All", "Work", "Home"])
        #expect(items.filter(\.isSelected).map(\.id) == [home.id])
        served.store.stop()
    }

    /// Choosing an item sends `group.select` to the local store, nothing for All.
    @Test func choosingAnItemSelectsItOnTheStore() async {
        let served = ServedStore()
        await served.connect([])
        await served.send(groups: GroupList(groups: [work], selected: nil))
        let requests = SectionRequests()
        GroupCommand.select(work.id, on: served.store, requests: requests)
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.groupSelect)
        #expect(request?.params == #"{"group":"\#(work.id.uuidString)"}"#)
        served.answer(request)
        GroupCommand.select(nil, on: served.store, requests: requests)
        request = await served.request(2)
        #expect(request?.method == ControlMethod.groupSelect)
        #expect(request?.params == "{}")
        served.store.stop()
    }
}
